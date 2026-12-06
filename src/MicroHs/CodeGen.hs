module MicroHs.CodeGen where
import Prelude(); import MHSPrelude
import Data.List
import Data.Char(ord)
import qualified MicroHs.IdentMap as M
import Data.Maybe
import MicroHs.Desugar(LDef)
import MicroHs.EncodeData(encList)
import MicroHs.Exp
import MicroHs.Expr(Lit(..), errorMessage, HasLoc(..))
import MicroHs.Ident(Ident, showIdent, mkIdent)
import MicroHs.State
import MicroHs.AbstractESC

type Arity = Int
type Ptr = Int

-- This IR is closer to machine's program representation
data Atom
  = Prm String -- Y, seq, operators and other `LPrim`
  | Int Int
  | Float Double -- host literal value; target encoding is deferred
  | Com Arity Ptr -- Pointer to the comb image
  | Fun Ptr -- Pointer to the heap image
  | Ptr Ptr Bool -- Pointer to other Apps within AExp
  | Apt Ptr Bool -- Argument pointer
  deriving(Show)
  
type App = [Atom]
type AExp = [App]

expToAtom :: Exp -> Atom
expToAtom ae =
  case ae of
    Var f -> if "FUN" `isPrefixOf` i then Fun $ read (drop 3 i)
               else error ("Strange Var exists: " ++ i) where i = showIdent f
    Lit (LInt i) -> Int i
    Lit (LDouble d)
      | d - d /= 0 -> error "Ouros: non-finite floating-point literal"
      | otherwise -> Float d
    Lit (LPrim s) -> Prm s
    Lit (LForImp s _) ->
      error ("Ouros cannot emit C foreign import: " ++ s)
    Sc _ _ _ -> error "Ouros: unextracted SC in atom lowering"
    Esc a (Cbp p) -> Com a p
    Arg i -> Apt i True -- temp value
    _ -> error $ "Not an Atom: " ++ show ae

-- Lower a spine from right to left, preserving the original child order
-- and numbering.  Child indices are relative to the list after the root.
expToAExp :: Bool -> Exp -> AExp
expToAExp onComb e = root : children []
  where
    (root, (_, children)) = runState (lower e []) (0, id)
    lower :: Exp -> App -> State (Int, [App] -> [App]) App
    lower (App f a) tailAtoms = do
      atom <- lowerArg a
      lower f (atom : tailAtoms)
    lower atom tailAtoms = return (expToAtom atom : tailAtoms)
    lowerArg :: Exp -> State (Int, [App] -> [App]) Atom
    lowerArg a@(App _ _) = do
      child <- lower a []
      (next, acc) <- get
      put (next + 1, acc . (child :))
      return (Ptr next onComb)
    lowerArg atom = return (expToAtom atom)

-- The numbering map already contains final references or atomic values.
-- Do not recursively follow aliases: aliases are represented by heap Apps.
substVar :: M.Map Exp -> Exp -> Exp
substVar m (Var n) = findIdentIn n m
substVar m (App f a) = App (substVar m f) (substVar m a)
substVar _ e = e

findIdentIn :: Ident -> M.Map Exp -> Exp
findIdentIn n m = fromMaybe
  (errorMessage (getSLoc n) $ "No definition found for: " ++ showIdent n) $
  M.lookup n m

-- Expand string literals BEFORE compileEsc (called from Compile.hs for
-- Ouros targets).  Doing this after abstraction inserts an arbitrarily deep
-- list spine into an existing Esc body, violating the reducer format.
-- The resulting O/K primitives are handled by compileEsc's removeSKI pass.
lowerStrings :: Exp -> Exp
lowerStrings ae =
  case ae of
    -- encList uses O/K primitives; compileEsc turns these into supported
    -- Sc combinators before the Ouros ROM serializer sees the expression.
    Lit (LStr cs) -> encList (map (Lit . LInt . ord) cs)
    App f a -> App (lowerStrings f) (lowerStrings a)
    Lam x e -> Lam x (lowerStrings e)
    Esc ar e -> Esc ar (lowerStrings e)
    _ -> ae

-- MicroHs desugars non-exhaustive matches to an ordinary call to
-- Control.Exception.Internal.patternMatchFail, which depends on the native
-- exception/FFI runtime.  Ouros has a dedicated error Atom instead.
--
-- Keep this Ouros-only (CodeGen is not used by native MicroHs output).
-- Match the fully applied compiler-generated call, not arbitrary imports;
-- legitimate uses of foreign functions must still fail validation.
--
-- Run before compileEsc when possible, and again here as a safeguard for
-- previously compiled/cache-loaded module definitions.
lowerOurosPatternFailures :: Exp -> Exp
lowerOurosPatternFailures ex =
  case ex of
    App (Var f) _
      | showIdent f == "Control.Exception.Internal.patternMatchFail" ->
          Lit (LPrim "error0")
    App f x -> App (lowerOurosPatternFailures f) (lowerOurosPatternFailures x)
    Lam x body -> Lam x (lowerOurosPatternFailures body)
    Esc ar body -> Esc ar (lowerOurosPatternFailures body)
    other -> other

-- Takes the result of abstraction, generate heap image and comb image
codeGen :: (Ident, [LDef]) -> ([LDef], [AExp], [AExp])
codeGen (mainName, ds) =
  let
    -- Strings were lowered ahead of abstraction.  Do not lower them here:
    -- new Apps introduced within Esc bodies would bypass hardware limits.
    -- Some imports may come from cache; eliminate the synthetic exception
    -- dependency on the final combined graph before dead-code elimination.
    ourosDefs = [ (i, lowerOurosPatternFailures e) | (i, e) <- ds ]
    removed = rejectForeignImports (deadRemove (mainName, resolveAliases ourosDefs))
    absorbed = absorbSingleton removed
    -- Recheck the complete record after the backend rewrite.
    (heap, comb) = extractCombs (validateOurosArgs absorbed)
    -- Address zero must exist even when main is an atom.
    singletons = collectSingleton (filter ((/= mainName) . fst) heap)
    (heap', varMap) = numberFuns comb (mainName, heap) singletons
    comb' = map (expToAExp True . substVar varMap) comb
    checkedHeap = zipWith checkHeapAExp [0..] (map splitHeapAExp heap')
    checkedComb = zipWith checkCombAExp [0..] comb'
  in (removed, checkedHeap, dashArgs checkedComb)

-- Keep the arity and the body together until validation is complete.
validateOurosArgs :: [LDef] -> [LDef]
validateOurosArgs = map (\(name, e) -> (name, check name False e))
  where
    check name inBody (App f a) = App (check name inBody f) (check name inBody a)
    check name _ sc@(Sc _ _ _) = check name False (scToEsc sc)
    check name _ e@(Esc ar bd)
      | fitsEsc ar bd = Esc ar (check name True bd)
      | otherwise = bad name e
    check name _ e@(Lam _ _) = bad name e
    check name False e@(Arg _) = bad name e
    check _ _ e = e
    bad name e = error ("invalid Ouros expression in " ++ showIdent name ++ ": " ++ show e)

-- A second, backend-level guard: every emitted reducer record must fit
-- in the physical format even if a future optimization changes an Esc body.
checkCombAExp :: Int -> AExp -> AExp
checkCombAExp i ae
  | length ae > 8 = bad "more than seven nested Apps"
  | any ((> 8) . length) ae = bad "App wider than eight Atoms"
  | any (any isNestedPtr) (drop 1 ae) = bad "nested App points to another nested App"
  | any (any invalidComArity) ae = bad "Com arity outside 0..7"
  | otherwise = ae
  where
    bad reason = error ("invalid Ouros comb AExp" ++ show i ++ ": " ++ reason)
    isNestedPtr (Ptr _ True) = True
    isNestedPtr _ = False

-- Heap Apps are unrestricted in nesting depth, but every physical App
-- must contain at most eight Atoms.  A wide left-associated application
-- [a,b,c,d,e,f,g,h,i] becomes:
--
--   root:   [Ptr n False, i]
--   app n:  [a,b,c,d,e,f,g,h]
--
-- When an App needs several chunks, each new chunk points to the preceding
-- chunk.  Existing nested-App indices (0 .. length ae - 2) are kept intact:
-- new chunks are appended AFTER all original Apps.  Therefore no existing
-- Ptr needs to be renumbered, and the new Ptr indices are allocated
-- consecutively from length ae - 1.
--
-- Do NOT apply this to combinator bodies: the reducer ROM forbids a nested
-- App from pointing to another nested App, so comb size is checked instead.
splitHeapAExp :: AExp -> AExp
splitHeapAExp ae =
  let
    (_, pieces) = mapAccumL splitOne (length ae - 1) ae
  in map fst pieces ++ concatMap snd pieces
  where
    splitOne :: Int -> App -> (Int, (App, [App]))
    splitOne next atoms =
      let (root, extra) = splitWide next atoms
      in (next + length extra, (root, extra))

    splitWide :: Int -> App -> (App, [App])
    splitWide next atoms =
      case splitAt 8 atoms of
        (prefix, []) -> (prefix, [])
        (prefix, suffix) ->
          let (root, further) = splitWide (next + 1) (Ptr next False : suffix)
          in (root, prefix : further)

checkHeapAExp :: Int -> AExp -> AExp
checkHeapAExp i ae
  | any ((> 8) . length) ae =
      error ("invalid Ouros heap AExp" ++ show i ++ ": App wider than eight Atoms")
  | any (any invalidComArity) ae =
      error ("invalid Ouros heap AExp" ++ show i ++ ": Com arity outside 0..7")
  | otherwise = ae

-- The backend must never emit a negative or unencodable Com arity.
-- The limit matches the maximum supported Ouros combinator arity.
invalidComArity :: Atom -> Bool
invalidComArity (Com ar _) = ar < 0 || ar > 7
invalidComArity _ = False

-- The standalone Ouros target cannot call native MicroHs C FFI entries.
-- Check only live bindings (after deadRemove), and report their original
-- names before singleton substitution obscures the provenance.  In
-- particular, showLit prints LForImp "pokeWord" as "^pokeWord".
rejectForeignImports :: [LDef] -> [LDef]
rejectForeignImports ds =
  case [ (showIdent name, imp)
       | (name, body) <- ds
       , imp <- foreignImports body ] of
    [] -> ds
    (name, imp) : _ ->
      error ("Ouros: reachable C foreign import " ++ show imp ++
             " in binding " ++ name ++
             ". Replace this dependency with NanoPrelude/Ouros primitives.")
  where
    foreignImports :: Exp -> [String]
    foreignImports (Lit (LForImp imp _)) = [imp]
    foreignImports (App f x) = foreignImports f ++ foreignImports x
    foreignImports (Lam _ body) = foreignImports body
    foreignImports (Esc _ body) = foreignImports body
    foreignImports _ = []

-- Shortcut acyclic global alias chains without copying their target Apps.
-- A cyclic or unresolved chain is left unchanged.  This also rewrites ROM
-- references; address zero is still allocated by numberFuns for main.
resolveAliases :: [LDef] -> [LDef]
resolveAliases ds = [(i, walk e) | (i, e) <- ds]
  where
    defs = M.fromList ds
    aliases = M.fromList [(i, Var (fromMaybe i (resolve [] i))) | (i, Var _) <- ds]
    resolve seen i
      | i `elem` seen = Nothing
      | otherwise = case M.lookup i defs of
          Just (Var j) -> resolve (i:seen) j
          Just _ -> Just i
          Nothing -> Nothing
    walk e@(Var i) = fromMaybe e (M.lookup i aliases)
    walk (App f a) = App (walk f) (walk a)
    walk (Esc ar b) = Esc ar (walk b)
    walk e = e

-- Mark each binding before walking its dependencies, including recursive
-- definitions.  The difference list preserves root-first traversal order.
deadRemove :: (Ident, [LDef]) -> [LDef]
deadRemove (mainName, ds) = result []
  where
    defs = M.fromList ds
    (_, (_, result)) = runState (visit mainName) (M.empty, id)
    visit :: Ident -> State (M.Map Exp, [LDef] -> [LDef]) ()
    visit n = do
      (seen, acc) <- get
      case M.lookup n seen of
        Just _ -> return ()
        Nothing -> do
          let e = findIdentIn n defs
          put (M.insert n e seen, acc . ((n, e) :))
          mapM_ visit (freeVars e)

-- Embed atomic supplied arguments only.  Never inline a captured App:
-- that App is precisely the shared free expression lifted by abstraction.
-- Leave at least one formal argument and preserve any over-application.
absorbSingleton :: [LDef] -> [LDef]
absorbSingleton = map (\(n, e) -> (n, walk e))
  where
    walk e =
      case spine e of
        (Esc ar bd, args) | ar > 0 ->
          let (candidates, rest) = splitAt (ar - 1) (map walk args)
              (bd', kept) = absorbArgs bd 0 candidates
              ar' = ar - length candidates + length kept
          in apps (Esc ar' bd') (kept ++ rest)
        (h, args) -> apps h (map walk args)

    absorbArgs bd _ [] = (bd, [])
    absorbArgs bd offset (a:as)
      | isSingle a = absorbArgs (mapExpOnArg substitute bd) offset as
      | otherwise = let (bd', kept) = absorbArgs bd (offset + 1) as
                    in (bd', a : kept)
      where
        substitute (Arg i)
          | i == offset = a
          | i > offset = Arg (i - 1)
          | otherwise = Arg i
        substitute e = e

isSingle :: Exp -> Bool
isSingle (App _ _) = False
isSingle _ = True

-- Atomic values may be substituted for their names, but aliases are kept
-- as heap nodes.  This avoids recursively expanding alias cycles and
-- preserves address zero when main itself is an alias.
collectSingleton :: [LDef] -> M.Map Exp
collectSingleton = M.fromList . filter (inlineable . snd)
  where
    inlineable (Var _) = False
    inlineable e = isSingle e

-- Assign indices before following edges.  Visit all emitted ROM bodies as
-- well as the root graph: even a ROM-only global reference needs an address.
numberFuns :: [Exp] -> (Ident, [LDef]) -> M.Map Exp -> ([AExp], M.Map Exp)
numberFuns combs (mainName, ds) singletons =
  (map (expToAExp False . substVar numbered) (result []), numbered)
  where
    defs = M.fromList ds
    (_, (_, numbered, result)) = runState visitAll (0, singletons, id)
    visitAll = do
      visit mainName
      mapM_ (mapM_ visit . freeVars) combs
    visit :: Ident -> State (Int, M.Map Exp, [Exp] -> [Exp]) ()
    visit n = do
      (next, seen, acc) <- get
      case M.lookup n seen of
        Just _ -> return ()
        Nothing -> do
          let e = findIdentIn n defs
          let ref = Var (mkIdent ("FUN" ++ show next))
          put (next + 1, M.insert n ref seen, acc . (e :))
          mapM_ visit (freeVars e)

-- The arity is stored in each Com atom, not in its ROM body.  Intern equal
-- bodies across SCs and ESCs, including the three ABI-reserved records.
-- Float bodies are deliberately not interned via Exp's Eq: +0 and -0
-- compare equal but must not be merged.
type CombTable = ([(Exp, Int)], [Exp] -> [Exp], Int)

defaultCombs :: [Exp]
defaultCombs = [Arg 0, Arg 1, App (App (Arg 2) (Arg 0)) (Arg 1)]

extractCombs :: [LDef] -> ([LDef], [Exp])
extractCombs ds = (ds', result [])
  where
    initial = (zip defaultCombs [0..], (defaultCombs ++), length defaultCombs)
    (ds', (_, result, _)) = runState (mapM extractDef ds) initial
    extractDef (n, e) = do
      e' <- extract e
      return (n, e')
    extract :: Exp -> State CombTable Exp
    extract (App f a) = do
      f' <- extract f
      a' <- extract a
      return (App f' a')
    extract sc@(Sc _ _ _) = extract (scToEsc sc)
    extract (Esc ar body) = do
      body' <- extract body
      (seen, acc, next) <- get
      let reusable = not (containsFloat body')
      case if reusable then lookup body' seen else Nothing of
        Just i -> return (Esc ar (Cbp i))
        Nothing -> do
          let seen' = if reusable then (body', next) : seen else seen
          put (seen', acc . (body' :), next + 1)
          return (Esc ar (Cbp next))
    extract e = return e
    containsFloat (Lit (LDouble _)) = True
    containsFloat (App f a) = containsFloat f || containsFloat a
    containsFloat _ = False

dashArgs :: [AExp] -> [AExp]
dashArgs =
  let
    matchArg :: Atom -> Int -> Bool
    matchArg (Apt p _) p' = p == p'
    matchArg _ _ = False
    countArg :: AExp -> Int -> Int
    countArg aexp p = sum (map (length . filter (`matchArg` p)) aexp)
    onArg :: AExp -> Atom -> Atom
    onArg aexp a@(Apt p _) = if countArg aexp p > 1 then Apt p False else a
    onArg _ a = a
    walk :: AExp -> AExp
    walk aexp =
      map (map (onArg aexp)) aexp
  in map walk

