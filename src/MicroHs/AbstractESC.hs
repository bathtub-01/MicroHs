-- Bottom-up bracket abstraction for Ouros extended structured combinators.
module MicroHs.AbstractESC(
  compileEsc, compileEscCompact, compileEscFullLazy,
  scToEsc, fitsEsc, fitsRecord, pullout, mapExpOnArg, mapExpOnArgInt, cheapPap,
  ) where
import Prelude(); import MHSPrelude
import MicroHs.Ident
import MicroHs.Exp
import MicroHs.Expr(Lit(..))
import Data.List

data Policy = Compact | PreserveFree

compileEsc, compileEscCompact, compileEscFullLazy :: Exp -> Exp
compileEsc = compileEscCompact
compileEscCompact = compileWith Compact
compileEscFullLazy = compileWith PreserveFree

compileWith :: Policy -> Exp -> Exp
compileWith policy = validate . etaRewrite . walk . removeSKI
  where
    walk (App f a) = App (walk f) (walk a)
    walk (Lam x b) = abstract policy [] x b
    walk e = e

-- Keep the original primitive-to-SC mapping. SCs remain atomic during
-- abstraction and are converted by CodeGen when necessary.
removeSKI :: Exp -> Exp
removeSKI (App f a) = App (removeSKI f) (removeSKI a)
removeSKI (Lam x b) = Lam x (removeSKI b)
removeSKI e@(Lit (LPrim op)) = case lookup op primitiveCombs of
  Just sc -> sc
  Nothing -> e
removeSKI e = e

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
  | ar >= 0 && ar <= 7 && length is == getHoles pat && all (\i -> i >= 0 && i < ar) is =
      Esc ar (fromPat pat is (map Arg [0..]))
scToEsc e = error ("invalid structured combinator: " ++ show e)

-- The only hardware-specific test in the merge rules. The three limits
-- are maximum arity, atoms per App, and direct child Apps (depth one).
fitsEsc :: Int -> Exp -> Bool
fitsEsc = fitsRecord 7 8 7

fitsRecord :: Int -> Int -> Int -> Int -> Exp -> Bool
fitsRecord maxAr maxAtoms maxChildren ar b =
  ar >= 0 && ar <= maxAr && all (\i -> i >= 0 && i < ar) (pullout b) &&
  length as < maxAtoms && length children <= maxChildren && all fitsChild children
  where
    (_, as) = spine b
    children = filter isApp as
    fitsChild e = let (_, args) = spine e
                  in length args < maxAtoms && all (not . isApp) args

isApp :: Exp -> Bool
isApp (App _ _) = True
isApp _ = False

-- An underapplied ESC: first n formals are captures, formal n is the
-- current binder, and later formals are residual parameters of an inner
-- lambda. Compact supports non-unary forms; PreserveFree uses unary forms.
data Fragment = Fragment Int Exp [Exp]
data Abstracted = Free Exp | Open Fragment

emit :: Fragment -> Exp
emit (Fragment ar b as) = apps (Esc ar b) as

unary :: Fragment -> Bool
unary (Fragment ar _ as) = ar == length as + 1

unused :: Fragment -> Bool
unused (Fragment _ b as) = length as `notElem` pullout b

-- The original Compact base cases. Global names and literals are embedded;
-- outer locals stay visible to their own abstraction as supplied captures.
abstract :: Policy -> [Ident] -> Ident -> Exp -> Exp
abstract policy outer x = emit . materialise outer . build
  where
    build (Var y) | x == y = Open (Fragment 1 (Arg 0) [])
    build (App f a) = combine policy outer (build f) (build a)
    build (Lam y b) = build (argReorder policy x (etaRewrite (abstract policy (x:outer) y b)))
    build e = case policy of
      PreserveFree -> Free e
      Compact -> Open (compactAtom outer e)

constantFragment :: [Ident] -> Exp -> Fragment
constantFragment outer e@(Var y) | y `elem` outer = Fragment 2 (Arg 0) [e]
constantFragment _ e@(App _ _) = Fragment 2 (Arg 0) [e]
constantFragment _ e = Fragment 1 e []

compactAtom :: [Ident] -> Exp -> Fragment
compactAtom outer e@(Esc ar b)
  | fitsEsc (ar+1) shifted = Fragment (ar+1) shifted []
  | otherwise = constantFragment outer e
  where shifted = mapExpOnArgInt (+1) b
compactAtom outer e = constantFragment outer e

materialise :: [Ident] -> Abstracted -> Fragment
materialise outer (Free e) = constantFragment outer e
materialise _ (Open f) = f

-- S (K f) (K a) = K (f a), before absorption, in FullLazy only.
-- Delay materialising K until the maximal binder-free App is known.
combine :: Policy -> [Ident] -> Abstracted -> Abstracted -> Abstracted
combine PreserveFree _ (Free f) (Free a) = Free (App f a)
combine _ outer f a = Open (combineFragments (materialise outer f) (materialise outer a))

-- The three original strategies: absorb, extend, add. No partitioning or
-- alternative frontier. Construct the candidate then check the actual
-- record rather than predicting its shape with separate depth conditions.
combineFragments :: Fragment -> Fragment -> Fragment
combineFragments f a = choose [absorb f a, extend f a]
  where
    choose (Just c@(Fragment ar b _):cs)
      | fitsEsc ar b = c
      | otherwise = choose cs
    choose (Nothing:cs) = choose cs
    choose [] = addition f a

-- Absorption: two unary fragments form an application. A non-unary left
-- consumes its next residual formal by substituting the right body. A
-- non-unary right denotes a function value, not a unary template.
absorb :: Fragment -> Fragment -> Maybe Fragment
absorb f@(Fragment ar b fs) a@(Fragment _ d as)
  | not (unary a) = Nothing
  | unary f = Just (Fragment (n+m+1) (App left right) captures)
  | not (isApp right) || length (filter (== n+1) (pullout b)) <= 1 =
      Just (Fragment (ar+m-1) (mapExpOnArg substitute b) captures)
  | otherwise = Nothing
  where
    n = length fs
    m = length as
    captures = fs ++ as
    x = n+m
    left = mapExpOnArgInt (\i -> if i == n then x else i) b
    right = mapExpOnArgInt (+n) d
    substitute (Arg i)
      | i < n = Arg i
      | i == n = Arg x
      | i == n+1 = right
      | otherwise = Arg (i+m-1)
    substitute e = e

-- Extension: keep the left template and preserve the right as a value
-- or auxiliary function. Do not forward x to an unused right fragment.
-- For a non-unary left, consume one residual formal instead of appending.
extend :: Fragment -> Fragment -> Maybe Fragment
extend f@(Fragment ar b fs) a
  | unary f = Just (Fragment (ar+1) (App left argument) captures)
  | not (isApp argument) || length (filter (== n+1) (pullout b)) <= 1 =
      Just (Fragment ar (mapExpOnArg substitute b) captures)
  | otherwise = Nothing
  where
    n = length fs
    captures = fs ++ [if unused a then discard a else etaRewrite (emit a)]
    argument = if unused a then Arg n else App (Arg n) (Arg (n+1))
    left = mapExpOnArgInt (\i -> if i == n then n+1 else i) b
    substitute (Arg i)
      | i == n = Arg (n+1)
      | i == n+1 = argument
      | otherwise = Arg i
    substitute e = e

-- Addition: classical K/B/C/S. These templates always fit Ouros. Unused
-- binders are removed before passing either preserved expression onward.
addition :: Fragment -> Fragment -> Fragment
addition f a = case (unused f, unused a) of
  (True, True) -> Fragment 2 (Arg 0) [App (discard f) (discard a)]
  (True, False) -> Fragment 3 (App (Arg 0) (App (Arg 1) (Arg 2))) [discard f, opaque a]
  (False, True) -> Fragment 3 (app2 (Arg 0) (Arg 2) (Arg 1)) [opaque f, discard a]
  (False, False) -> Fragment 3 (App (App (Arg 0) (Arg 2)) (App (Arg 1) (Arg 2))) [opaque f, opaque a]
  where opaque = etaRewrite . emit

-- Remove an unused current formal, shifting residual formals down.
discard :: Fragment -> Exp
discard f@(Fragment ar b as)
  | unused f = etaRewrite (apps (Esc (ar-1) (mapExpOnArgInt shift b)) as)
  | otherwise = error "Ouros: cannot discard a used formal"
  where
    n = length as
    shift i | i < n = i
            | i > n = i-1
            | otherwise = error "Ouros: discarded formal in body"

-- Reorder supplied arguments so the captured outer binder is last. A
-- direct index mapping replaces compress/refill and sentinel indices.
-- Compact retains equal-argument compression. FullLazy only coalesces
-- identical variables, not independent free application occurrences.
argReorder :: Policy -> Ident -> Exp -> Exp
argReorder policy x e = case spine e of
  (Esc ar b, args@(_:_)) ->
    let (supplied, rest) = splitAt ar args
        (unique, slots) = foldl add ([], []) supplied
        order = case elemIndex (Var x) unique of
          Nothing -> [0..length unique-1]
          Just i -> [j | j <- [0..length unique-1], j /= i] ++ [i]
        ordered = map (unique !!) order
        n = length supplied
        m = length unique
        redirect i | i >= n = i-n+m
                   | otherwise = case elemIndex (slots !! i) order of
                       Just j -> j
                       Nothing -> error "Ouros: missing reordered argument"
    in apps (Esc (ar-n+m) (mapExpOnArgInt redirect b)) (map (argReorder policy x) ordered ++ rest)
  (h, args) -> apps h (map (argReorder policy x) args)
  where
    add (es, slots) a = case findIndex (same a) es of
      Just i -> (es, slots ++ [i])
      Nothing -> (es ++ [a], slots ++ [length es])
    same a b = case policy of
      Compact -> a == b
      PreserveFree -> case a of
        Var _ -> a == b
        _ -> False

-- Original extensional eta contraction and conservative compile-time
-- reduction: saturated ESC, atomic actuals, no repeated formal. No
-- global unfolding or post-covering search. Preserve nested Arg scopes.
etaRewrite :: Exp -> Exp
etaRewrite = etaApply . etaShrink

etaShrink :: Exp -> Exp
etaShrink (App f a) = App (etaShrink f) (etaShrink a)
etaShrink (Esc ar b) = shrink ar b
  where
    shrink n (App f (Arg i)) | n > 0, i == n-1, i `notElem` pullout f = shrink (n-1) f
    shrink n e = Esc n e
etaShrink e = e

etaApply :: Exp -> Exp
etaApply e = case spine e of
  (Esc ar b, args)
    | ar == 0 -> etaApply (apps b (map etaApply args))
    | length args >= ar, all (not . isApp) actual, noDuplicates (pullout b) ->
        etaApply (apps (mapExpOnArg subst b) rest)
    | otherwise -> apps (Esc ar b) args'
    where
      args' = map etaApply args
      (actual, rest) = splitAt ar args'
      subst (Arg i) = actual !! i
      subst a = a
  (h, args) -> apps h (map etaApply args)

noDuplicates :: [Int] -> Bool
noDuplicates [] = True
noDuplicates (i:is) = i `notElem` is && noDuplicates is

-- Optional optimisation: statically known partial applications whose
-- immediate arguments are atoms.  Unknown functions, saturated Apps,
-- error, Y, seq and I/O are deliberately not classified as cheap PAPs.
cheapPap :: Exp -> Bool
cheapPap e =
  case spine e of
    (Esc ar _, as) -> partial ar as
    (Sc ar _ _, as) -> partial ar as
    (Lit (LPrim op), as) ->
      op `elem` binaryOps && partial 2 as
    _ -> False
  where
    partial ar as = not (null as) && length as < ar && all (not . isApp) as

binaryOps :: [String]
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
    walk _ sc@(Sc _ _ _) = case scToEsc sc of
      Esc ar b | fitsEsc ar b -> sc
      _ -> error ("invalid Ouros SC record: " ++ show sc)
    walk _ e@(Lam _ _) = error ("Ouros: residual lambda: " ++ show e)
    walk _ e@(Esc ar bd)
      | fitsEsc ar bd = Esc ar (walk True bd)
      | otherwise = error ("invalid Ouros ESC record: " ++ show e)
    walk False e@(Arg _) = error ("Ouros: argument outside template: " ++ show e)
    walk _ e = e
