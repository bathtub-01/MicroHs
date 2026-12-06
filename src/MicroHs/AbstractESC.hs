-- Multi-binder, sharing-aware expression covering for Ouros ESCs.
module MicroHs.AbstractESC(
  compileEsc, compileEscCompact, compileEscFullLazy, compileEscWithArities, knownArity,
  scToEsc, fitsEsc, pullout, mapExpOnArg, mapExpOnArgInt, cheapPap,
  ) where
import Prelude(); import MHSPrelude
import MicroHs.Ident
import MicroHs.Exp
import MicroHs.Expr(Lit(..))
import Data.List
import qualified MicroHs.IdentMap as M

-- Compact is the default: do not split a source lambda group solely
-- for sharing. Free applications outside the whole group can still be
-- captured; sharing across partial applications can be lost.
-- PreserveFree retains every maximal free application.
data Policy = PreserveFree | Compact

compileEsc, compileEscCompact, compileEscFullLazy :: Exp -> Exp
compileEsc = compileEscCompact
compileEscCompact = compileWith Compact M.empty
compileEscFullLazy = compileWith PreserveFree M.empty

compileEscWithArities :: Bool -> M.Map Int -> Exp -> Exp
compileEscWithArities full = compileWith (if full then PreserveFree else Compact)

-- Syntactically known function arity; do not guess through arbitrary Apps.
knownArity :: Exp -> Maybe Int
knownArity e@(Lam _ _) = Just (count e)
  where count (Lam _ b) = 1 + count b
        count _ = 0
knownArity e = case spine e of
  (Esc ar _, as) | length as < ar -> Just (ar - length as)
  (Sc ar _ _, as) | length as < ar -> Just (ar - length as)
  (Lit (LPrim op), as) | op `elem` binaryOps, length as < 2 -> Just (2 - length as)
  _ -> Nothing

compileWith :: Policy -> M.Map Int -> Exp -> Exp
compileWith policy known = validate . finish . walk []
  where
    finish = case policy of
      Compact -> simplifyTemplates
      PreserveFree -> id
    walk env (App f a) = App (walk env f) (walk env a)
    walk env (Lam x e) =
      let (xs, b) = group [x] e
      in abstractGroup policy known env xs (walk (env ++ xs) b)
    walk _ sc@(Sc _ _ _) = scToEsc sc
    walk _ (Lit (LPrim s)) =
      case lookup s primitiveCombs of
        Just sc -> scToEsc sc
        Nothing -> Lit (LPrim s)
    walk _ e = e
    -- Stop at a shadowing binder, preserving the original lexical scope.
    group xs (Lam x e) | x `notElem` xs = group (xs ++ [x]) e
    group xs e = (xs, e)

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

-- A lambda group is compiled in stages.  A stage is a set of consecutive
-- binders with no required sharing boundary between them.  The body is
-- lambda-free, but can contain closures from nested lambda groups.
abstractGroup :: Policy -> M.Map Int -> [Ident] -> [Ident] -> Exp -> Exp
abstractGroup _ _ _ [] e = e
abstractGroup policy known outer xs e
  -- Eta is deliberately extensional (as in the original SC compiler).
  | App f (Var v) <- e, v == last xs, v `notElem` freeVars f =
      abstractGroup policy known outer (init xs) f
  | boundary > 0 = split boundary
  | length xs > 7 = split 7
  | Just result <- promote env xs e = result
  | validRoot n whole = close n whole
  | not (null candidates) = close n (head (sortBy (\a b -> compare (rank n a) (rank n b)) candidates))
  | n > 1 = split (n - 1)
  | otherwise = error ("Ouros: no legal expression cut: " ++ show e)
  where
    n = length xs
    env = Env policy known outer xs
    boundary = case policy of
      Compact -> 0
      PreserveFree -> sharingBoundary env e
    split i = abstractGroup policy known outer (take i xs)
                (abstractGroup policy known (outer ++ take i xs) (drop i xs) e)
    whole = direct env False e
    candidates = filter (validRoot n) (cover env False e ++ contextCuts env e)

-- Only the outer locals need capture slots.  Global names can be emitted
-- directly as ROM atoms (CodeGen already supports global ROM references).
-- Known arities are used only for names not shadowed by a local binder.
data Env = Env Policy (M.Map Int) [Ident] [Ident]

binders :: Env -> [Ident]
binders (Env _ _ _ xs) = xs

locals :: Env -> [Ident]
locals (Env _ _ outer xs) = outer ++ xs

level :: Env -> Exp -> Int
level env e = maximum (0 : [i | (x, i) <- zip (binders env) [1..], x `elem` vs])
  where vs = freeVars e

-- Within a stage Compact still captures useful free argument thunks,
-- but permits reconstruction of function-spine prefixes and known PAPs.
-- Only PreserveFree uses sharingBoundary to split a source lambda group.
-- A stage boundary concerns construction, not eager evaluation.
protect :: Env -> Bool -> Exp -> Bool
protect (Env PreserveFree _ _ _) _ _ = True
protect env inHead e = not inHead && not (cheapIn env e)

sharingBoundary :: Env -> Exp -> Int
sharingBoundary env = go False
  where
    n = length (binders env)
    go inHead e@(App f a)
      | l > 0 && l < n && protect env inHead e = l
      | otherwise = max (go True f) (go False a)
      where l = level env e
    go _ _ = 0

cheapIn :: Env -> Exp -> Bool
cheapIn env@(Env _ known _ _) e = cheapPap e ||
  case spine e of
    (Var v, as) | v `notElem` locals env, Just ar <- M.lookup v known ->
      not (null as) && length as < ar && all (not . isApp) as
    _ -> False

-- A tile has a body, its external captures, and an estimate of additional
-- template invocations along the fully-demanded path.  Arg 0..n-1 are
-- stage binders; the capture slots follow them.  Embedded ESC indices
-- are lexical and are never rewritten by the enclosing tile.
data Tile = Tile [Exp] Exp Int

bodyOf :: Tile -> Exp
bodyOf (Tile _ b _) = b

capturesOf :: Tile -> [Exp]
capturesOf (Tile cs _ _) = cs

extraOf :: Tile -> Int
extraOf (Tile _ _ k) = k

atom :: Env -> Exp -> Tile
atom env e@(Var v) =
  case elemIndex v (binders env) of
    Just i -> Tile [] (Arg i) 0
    Nothing | v `elem` locals env -> capture env e
            | otherwise -> Tile [] e 0
atom env e
  | any (`elem` locals env) (freeVars e) =
      error ("Ouros: local variable hidden in template: " ++ show e)
  | otherwise = Tile [] e 0

capture :: Env -> Exp -> Tile
capture env e = Tile [e] (Arg (length (binders env))) 0

-- Add a capture, sharing variable references but never merging distinct
-- application occurrences (this is not common-subexpression elimination).
addCapture :: [Exp] -> Exp -> ([Exp], Int)
addCapture cs e@(Var _) = case elemIndex e cs of
  Just i -> (cs, i)
  Nothing -> (cs ++ [e], length cs)
addCapture cs e = (cs ++ [e], length cs)

mergeCaptures :: Int -> [Exp] -> [Exp] -> ([Exp], Int -> Int)
mergeCaptures n left right = (cs, redirect)
  where
    (cs, slots) = foldl add (left, []) right
    add (acc, is) e = let (acc', i) = addCapture acc e
                       in (acc', is ++ [i])
    redirect i | i < n = i
               | otherwise = n + slots !! (i - n)

join :: Int -> Tile -> Tile -> Tile
join n (Tile cs f k) (Tile ds a j) =
  Tile captures (App f (mapExpOnArgInt redirect a)) (k+j)
  where (captures, redirect) = mergeCaptures n cs ds

-- The maximal free expression is a capture, unless Compact explicitly
-- permits rebuilding it.  Direct construction requires no intermediate
-- unary abstraction or fusion.
direct :: Env -> Bool -> Exp -> Tile
direct env inHead e@(App f a)
  | level env e == 0 && protect env inHead e = capture env e
  | otherwise = join (length (binders env)) (direct env True f) (direct env False a)
direct env _ e = atom env e

usedSlots :: Int -> Tile -> [Int]
usedSlots n t = [i | i <- [0..n-1], i `elem` pullout (bodyOf t)]

-- Compact the live binder interface for a cut-out helper, not for a
-- source lambda group: the latter must retain its unused formal args.
reindex :: Int -> [Int] -> Tile -> Exp
reindex n used (Tile cs b _) = mapExpOnArgInt redirect b
  where
    redirect i | i >= n = i - n
               | otherwise = length cs + case elemIndex i used of
                   Just j -> j
                   Nothing -> error "Ouros: missing live binder"

validRoot :: Int -> Tile -> Bool
validRoot n t = fitsEsc (n + length (capturesOf t)) (reindex n [0..n-1] t)

validTile :: Int -> Tile -> Bool
validTile n t = fitsEsc (length used + length (capturesOf t)) (reindex n used t)
  where used = usedSlots n t

closeWith :: Int -> [Int] -> Tile -> Exp
closeWith n used t = apps (Esc (length used + length cs) (reindex n used t)) cs
  where cs = capturesOf t

close :: Int -> Tile -> Exp
close n = closeWith n [0..n-1]

-- Subtree cut: compile the child as a closure, and pass only its live
-- binders when invoking it.  The old extension/addition rules correspond
-- to taking one/both of these cuts in the unary case.
opaque :: Env -> Tile -> Tile
opaque env t = Tile cs (apps h (map Arg used)) (extraOf t + 1)
  where
    n = length (binders env)
    used = usedSlots n t
    helper = closeWith n used t
    Tile cs h _ = case helper of
      App _ _ -> capture env helper
      _ -> atom env helper

-- Keep several competing interfaces rather than committing greedily to
-- the largest child.  A local estimate is intentionally simple; no
-- claim of global optimality or strictness analysis is made.
rank :: Int -> Tile -> (Int, Int, Int, Int)
rank _ t = (extraOf t, length children, length (capturesOf t), size (bodyOf t))
  where
    children = filter isApp (snd (spine (bodyOf t)))
    size (App f a) = 1 + size f + size a
    size _ = 1

-- Distinct interfaces compete for a bounded frontier.  Keeping the
-- actual binder/capture sets avoids throwing out useful sharing choices.
interface :: Int -> Tile -> (Int, [Int], [Int], [Exp])
interface n t = (length as, map (length . snd . spine) (filter isApp as),
                 usedSlots n t, capturesOf t)
  where as = snd (spine (bodyOf t))

frontier :: Int -> [Tile] -> [Tile]
frontier n = take 6 . nubBy same . sortBy (\a b -> compare (rank n a) (rank n b)) . filter (validTile n)
  where same a b = interface n a == interface n b

cover :: Env -> Bool -> Exp -> [Tile]
cover env inHead e@(App f a)
  | level env e == 0 && protect env inHead e = [capture env e]
  | otherwise = frontier n ([join n p q | p <- left, q <- right] ++ freeFallback)
  where
    n = length (binders env)
    -- A long free prefix may not fit when reconstructed.  Keep its
    -- original application as the fallback rather than manufacturing
    -- an arity-zero helper or failing abstraction.
    freeFallback = [capture env e | level env e == 0]
    left = choices True f
    right = choices False a
    choices pos child = let ps = cover env pos child
      in ps ++ [opaque env p | level env child > 0, p <- take 2 ps]
cover env _ e = [atom env e]

-- Context cut: remove a disjoint set of dependent application occurrences
-- from a body.  The surrounding context becomes a function of the holes
-- and of any remaining live stage binders.  A producer constructs the
-- cut subexpressions and invokes that continuation.  Both are ordinary
-- ESCs, and neither forces a cut expression.
type Path = [Bool] -- False = function, True = argument

contextCuts :: Env -> Exp -> [Tile]
contextCuts env@(Env policy known outer xs) e =
  [ Tile cs b 1
  | paths <- pathSets, disjoint paths
  , let holes = take (length paths) fresh
        (ctx, pieces) = removeCuts (zip paths holes) e
        remaining = filter (`elem` freeVars ctx) xs
        ctxXs = remaining ++ holes
        ctxEnv = Env policy known outer ctxXs
        ct = direct ctxEnv False ctx
  , length ctxXs <= 7, validRoot (length ctxXs) ct
  , let k = close (length ctxXs) ct
        producer = apps k (map Var remaining ++ pieces)
        pt@(Tile cs b _) = direct env False producer
  , validRoot (length xs) pt
  ]
  where
    -- Bounded search: ten candidate occurrences, at most three holes,
    -- at most 80 sets.  Avoid large-body repeated scans altogether.
    paths0 = if treeSize e > 96 then [] else take 10 (collect [] e)
    collect p t@(App f a) =
      (if not (null p) && level env t > 0 then [p] else []) ++
      collect (p ++ [True]) a ++ collect (p ++ [False]) f
    collect _ _ = []
    pathSets = take 80 (concatMap (`subsets` paths0) [1,2,3])
    subsets 0 _ = [[]]
    subsets _ [] = []
    subsets k (p:ps) = map (p:) (subsets (k-1) ps) ++ subsets k ps
    disjoint [] = True
    disjoint (p:ps) = all (\q -> not (p `isPrefixOf` q || q `isPrefixOf` p)) ps && disjoint ps
    occupied = allVarsExp e ++ locals env
    fresh = filter (`notElem` occupied) [mkIdent ("$escCut$" ++ show i) | i <- [0::Int ..]]
    treeSize (App f a) = 1 + treeSize f + treeSize a
    treeSize _ = 1 :: Int

removeCuts :: [(Path, Ident)] -> Exp -> (Exp, [Exp])
removeCuts cuts e = (go [] e, map (\(p, _) -> at p e) cuts)
  where
    go p t = case lookup p cuts of
      Just h -> Var h
      Nothing -> case t of
        App f a -> App (go (p ++ [False]) f) (go (p ++ [True]) a)
        _ -> t
    at [] t = t
    at (False:p) (App f _) = at p f
    at (True:p) (App _ a) = at p a
    at _ _ = error "Ouros: invalid expression cut"

-- Fuse a statically underapplied ESC across an adjacent stage if doing so
-- does not rebuild a protected captured application.  Also inserts unused
-- binders into a PAP, replacing the old K-wrapping constant case.
promote :: Env -> [Ident] -> Exp -> Maybe Exp
promote env xs e = case spine e of
  (Esc ar b, as)
    | length as < ar, all eligible as,
      not (any (`elem` locals env) (freeVars b)) ->
        let (cs, actuals) = foldl place ([], []) as
            nc = length cs
            residual = ar - length as
            ar' = nc + n + residual
            shift i | i < n = nc + i
                    | otherwise = i - n
            subst (Arg i)
              | i < length as = mapExpOnArgInt shift (actuals !! i)
              | otherwise = Arg (nc + n + i - length as)
            subst t = t
            b' = mapExpOnArg subst b
        in if fitsEsc ar' b' then Just (apps (Esc ar' b') cs) else Nothing
  _ -> Nothing
  where
    n = length xs
    eligible a = not (isApp a) || level env a == 0 ||
      case env of Env Compact _ _ _ -> cheapIn env a; _ -> False
    place (cs, actuals) a =
      let Tile ds t _ = if isApp a && level env a == 0 then capture env a else direct env False a
          (cs', redirect) = mergeCaptures n cs ds
      in (cs', actuals ++ [mapExpOnArgInt redirect t])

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

binaryOps :: [String]
binaryOps = ["+", "-", "*", "div", "mod", "==", "/=", "<", "<=", ">", ">=",
                 "f+", "f-", "f*", "f/", "f==", "f/=", "f<", "f<=", "f>", "f>="]

-- Compact-only post-covering simplification.  Contract statically known
-- saturated ESCs inside a template, including an overapplied spine.  A
-- compound actual argument is represented by a single heap pointer at
-- runtime, so substituting it more than once could destroy sharing (or
-- duplicate effects).  An atomic Arg/Var, on the other hand, can be copied
-- without duplicating the graph to which it refers.
--
-- Never enter a nested ESC when substituting the enclosing ESC's Args.
-- Check the *entire* enclosing record after every candidate rewrite: a
-- locally legal replacement may make an enclosing child too deep or wide.
-- Keep heap-level applications and the FullLazy policy unchanged.  The
-- small per-record rewrite budget prevents unbounded compile-time reduction.
simplifyTemplates :: Exp -> Exp
simplifyTemplates (App f a) = App (simplifyTemplates f) (simplifyTemplates a)
simplifyTemplates (Esc ar b) = Esc ar (simplifyBody ar 8 (simplifyTemplates b))
simplifyTemplates e = e

simplifyBody :: Int -> Int -> Exp -> Exp
simplifyBody _ 0 b = b
simplifyBody ar fuel b =
  case [b' | b' <- contractions b, b' /= b, fitsEsc ar b'] of
    b' : _ -> simplifyBody ar (fuel - 1) b'
    [] -> b

-- One contraction at any application occurrence, root first.  Embedded
-- ESCs have their own argument scope and have already been simplified.
contractions :: Exp -> [Exp]
contractions e@(App f a) =
  here ++ [App f' a | f' <- contractions f] ++
          [App f a' | a' <- contractions a]
  where
    here = case reduceSaturated e of
      Just e' -> [e']
      Nothing -> []
contractions _ = []

reduceSaturated :: Exp -> Maybe Exp
reduceSaturated e = case spine e of
  (Esc ar b, as)
    | ar > 0, length as >= ar, fitsEsc ar b,
      all safe (zip [0..] actuals) ->
        Just (apps (mapExpOnArg subst b) rest)
    where
      (actuals, rest) = splitAt ar as
      indices = pullout b
      safe (i, a) = not (isApp a) || length (filter (== i) indices) <= 1
      subst (Arg i) = actuals !! i
      subst t = t
  _ -> Nothing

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
