-- Bracket abstraction for Ouros extended structured combinators.
module MicroHs.AbstractESC(
  compileEsc, compileEscCompact, compileEscFullLazy,
  scToEsc, fitsEsc, pullout, mapExpOnArg, mapExpOnArgInt, cheapPap,
  ) where
import Prelude(); import MHSPrelude
import MicroHs.Ident
import MicroHs.Exp
import MicroHs.Expr(Lit(..))
import Data.List

-- Compact mode is the default: it may rebuild a known partial application
-- of atomic arguments (sharing of the application cell may be lost).
-- PreserveFree retains every maximal free application.
data Policy = PreserveFree | Compact

compileEsc, compileEscCompact, compileEscFullLazy :: Exp -> Exp
compileEsc = compileEscCompact
compileEscCompact = compileWith Compact
compileEscFullLazy = compileWith PreserveFree

compileWith :: Policy -> Exp -> Exp
compileWith policy = validate . walk
  where
    walk (App f a) = App (walk f) (walk a)
    walk (Lam x e) = abstract policy x (walk e)
    walk sc@(Sc _ _ _) = scToEsc sc
    walk (Lit (LPrim s)) =
      case lookup s primitiveCombs of
        Just sc -> scToEsc sc
        Nothing -> Lit (LPrim s)
    walk e = e

-- These are the MicroHs combinator primitives, not the Ouros ALU ops.
primitiveCombs :: [(String, Exp)]
primitiveCombs =
  [ ("I", Sc 1 X [0])
  , ("K", Sc 2 X [0])
  , ("B", Sc 3 (At X (At X X)) [0,1,2])
  , ("S", Sc 3 (At (At X X) (At X X)) [0,2,1,2])
  , ("C", Sc 3 (At (At X X) X) [0,2,1])
  , ("A", Sc 2 X [1])
  , ("O", Sc 4 (At (At X X) X) [3,0,1])
  , ("P", Sc 3 (At (At X X) X) [2,0,1])
  , ("C'", Sc 4 (At (At X (At X X)) X) [0,1,3,2])
  , ("C'B", Sc 4 (At (At X X) (At X X)) [0,2,1,3])
  , ("U", Sc 2 (At X X) [1,0])
  , ("Z", Sc 3 (At X X) [0,1])
  , ("S'", Sc 4 (At (At X (At X X)) (At X X)) [0,1,3,2,3])
  , ("R", Sc 3 (At (At X X) X) [1,2,0])
  , ("K2", Sc 3 X [0])
  , ("B'", Sc 4 (At (At X X) (At X X)) [0,1,2,3])
  , ("K3", Sc 4 X [0])
  , ("K4", Sc 5 X [0])
  ]

scToEsc :: Exp -> Exp
scToEsc (Sc ar pat is)
  | ar >= 0 && ar <= 7 && all (\i -> i >= 0 && i < ar) is =
      Esc ar (fromPat pat is (map Arg [0..]))
scToEsc e = error ("invalid structured combinator: " ++ show e)

-- The hardware limits are expressed directly in terms of the App layout.
-- A record has one spine and up to seven direct child Apps; no child may
-- have a child of its own.  Each App contains at most eight Atoms.
fitsEsc :: Int -> Exp -> Bool
fitsEsc ar body =
  ar >= 0 && ar <= 7 && all (\i -> i >= 0 && i < ar) (pullout body) &&
  length args <= 7 && all fitsChild children
  where
    (_, args) = spine body
    children = filter isApp args
    fitsChild e = let (_, as) = spine e
                  in length as <= 7 && all (not . isApp) as

isApp :: Exp -> Bool
isApp (App _ _) = True
isApp _ = False

-- A plan represents a function of the current bound variable x.
-- Free e:    \x. e, where x is absent from e.
-- Open cs b: \x. b[x/Arg 0, cs[i]/Arg (i+1)].
-- Captures are external to the template.  In particular, a captured App is
-- never substituted into a template: it denotes an existing shared thunk.
-- Arg 0 is reserved for x until finish, independent of the capture count.
data Plan = Free Exp | Open [Exp] Exp

abstract :: Policy -> Ident -> Exp -> Exp
abstract policy x e =
  case build e of
    Free f -> constant f
    p -> case promote x e of
           Just f -> f
           Nothing -> finish p
  where
    build (Var y) | x == y = Open [] (Arg 0)
    build (App f a) = combine policy (build f) (build a)
    build atom
      | x `elem` freeVars atom =
          error ("Ouros: bound variable hidden in an ESC template: " ++ show atom)
      | otherwise = Free atom

-- The K rule is used before any fusion, not as its failure case.
-- S (K f) (K a) = K (f a).  Returning Free rather than emitting K early
-- lets a free application grow until its maximal boundary is reached.
combine :: Policy -> Plan -> Plan -> Plan
combine _ (Free f) (Free a) = Free (App f a)
combine policy f a = choose candidates
  where
    f' = asOpen policy f
    a' = asOpen policy a
    -- Absorb both, extend left, extend right, or add a new S/B/C-like
    -- template.  In the final candidate both branches are opaque captures,
    -- so it always fits (at most two captures plus x).
    candidates =
      [ joinOpen f' a'
      , joinOpen f' (opaque a)
      , joinOpen (opaque f) a'
      , joinOpen (opaque f) (opaque a)
      ]
    choose (p@(Open cs body):ps)
      | fitsEsc (length cs + 1) body = p
      | otherwise = choose ps
    choose _ = error "Ouros: no legal ESC application plan"

-- Free atoms are cheap, but a free variable must stay outside the template
-- until its enclosing lambda is abstracted.  This also keeps global names
-- visible to the backend.  Compact mode only relaxes known, cheap PAPs.
asOpen :: Policy -> Plan -> Plan
asOpen _ p@(Open _ _) = p
asOpen policy (Free e) =
  case policy of
    Compact | cheapPap e ->
      let (h, as) = spine e
      in foldl joinOpen (atomPlan h) (map atomPlan as)
    _ -> atomPlan e

atomPlan :: Exp -> Plan
atomPlan e@(Var _) = capture e
atomPlan e@(App _ _) = capture e
atomPlan e = Open [] e

capture :: Exp -> Plan
capture e = Open [e] (Arg 1)

opaque :: Plan -> Plan
opaque (Free e) = atomPlan e
opaque p = Open [finish p] (App (Arg 1) (Arg 0))

-- Merge capture lists by index substitution.  Deduplicate variable
-- references, not applications: this is not common subexpression
-- elimination, and in particular must not merge independent I/O calls.
joinOpen :: Plan -> Plan -> Plan
joinOpen (Open left f) (Open right a) =
  Open captures (App f (mapExpOnArgInt redirect a))
  where
    (captures, slots) = foldl add (left, []) right
    add (cs, is) e = let (cs', i) = addCapture cs e
                      in (cs', is ++ [i])
    redirect 0 = 0
    redirect i = slots !! (i - 1)
joinOpen _ _ = error "Ouros: expected open abstraction plans"

addCapture :: [Exp] -> Exp -> ([Exp], Int)
addCapture cs e@(Var _) =
  case elemIndex e cs of
    Just i -> (cs, i + 1)
    Nothing -> (cs ++ [e], length cs + 1)
addCapture cs e = (cs ++ [e], length cs + 1)

constant :: Exp -> Exp
constant e@(Esc ar body)
  | fitsEsc (ar + 1) shifted = Esc (ar + 1) shifted
  where shifted = mapExpOnArgInt (+ 1) body
constant e@(Lit _) = Esc 1 e
constant e = App (Esc 2 (Arg 0)) e

finish :: Plan -> Exp
finish (Free e) = constant e
finish (Open cs body) = closure cs 0 body

-- Reorder the captures before x, then any still-unapplied parameters.
-- This is a single, explicit bijection of formal parameter indices.
closure :: [Exp] -> Int -> Exp -> Exp
closure cs residual body = apps (Esc ar body') cs
  where
    n = length cs
    ar = n + 1 + residual
    body' = mapExpOnArgInt redirect body
    redirect 0 = n
    redirect i | i <= n = i - 1
               | otherwise = i

-- Safe non-unary fusion for nested lambdas.  The inner closure must be
-- statically underapplied, and x may occur only as a whole supplied
-- argument.  Any other supplied App remains a capture.  In particular,
-- never fuse a capture such as (fib x) across the next lambda boundary:
-- the resulting multi-argument combinator would recreate that thunk.
-- Unlike unrestricted eta reduction, this rule only exposes known WHNFs.
promote :: Ident -> Exp -> Maybe Exp
promote x e =
  case spine e of
    (Esc ar body, args)
      | length args < ar && Var x `elem` args &&
        all eligible args && x `notElem` freeVars body ->
          let (cs, actuals) = foldl place ([], []) args
              n = length args
              residual = ar - n
              body' = mapExpOnArg (\(Arg i) ->
                        if i < n then actuals !! i
                        else Arg (length cs + 1 + i - n)) body
          in if fitsEsc (length cs + 1 + residual) body'
               then Just (closure cs residual body')
               else Nothing
    _ -> Nothing
  where
    eligible a = a == Var x || x `notElem` freeVars a
    place (cs, as) a
      | a == Var x = (cs, as ++ [Arg 0])
      | otherwise = case atomPlan a of
          Open [] b -> (cs, as ++ [b])
          _ -> let (cs', i) = addCapture cs a
               in (cs', as ++ [Arg i])

-- Optional optimisation: statically known partial applications whose
-- immediate arguments are atoms.  Unknown functions, saturated Apps,
-- error, Y, seq and I/O are deliberately not classified as cheap PAPs.
cheapPap :: Exp -> Bool
cheapPap e =
  case spine e of
    (Esc ar _, as) -> partial ar as
    (Lit (LPrim op), as) ->
      op `elem` binaryOps && partial 2 as
    _ -> False
  where
    partial ar as = not (null as) && length as < ar && all (not . isApp) as
    binaryOps = ["+", "-", "*", "div", "mod", "==", "/=", "<", "<=", ">", ">=",
                 "f+", "f-", "f*", "f/", "f==", "f/=", "f<", "f<=", "f>", "f>="]

-- Arg indices are local to a template.  In particular, do not descend into
-- an embedded Esc when remapping the arguments of its enclosing Esc.
pullout :: Exp -> [Int]
pullout e = go e []
  where
    go (App f a) = go f . go a
    go (Arg i) = (i:)
    go _ = id

mapExpOnArg :: (Exp -> Exp) -> Exp -> Exp
mapExpOnArg f (App l r) = App (mapExpOnArg f l) (mapExpOnArg f r)
mapExpOnArg f a@(Arg _) = f a
mapExpOnArg _ e = e

mapExpOnArgInt :: (Int -> Int) -> Exp -> Exp
mapExpOnArgInt f = mapExpOnArg (\(Arg i) -> Arg (f i))

validate :: Exp -> Exp
validate = walk False
  where
    walk inBody (App f a) = App (walk inBody f) (walk inBody a)
    walk _ e@(Lam _ _) = error ("Ouros: residual lambda: " ++ show e)
    walk _ e@(Esc ar bd)
      | fitsEsc ar bd = Esc ar (walk True bd)
      | otherwise = error ("invalid Ouros ESC record: " ++ show e)
    walk False e@(Arg _) = error ("Ouros: argument outside template: " ++ show e)
    walk _ e = e
