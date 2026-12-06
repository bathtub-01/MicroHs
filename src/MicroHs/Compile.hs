-- Copyright 2023 Lennart Augustsson
-- See LICENSE file for full license.
module MicroHs.Compile(
  compileCacheTop,
  compileMany,
  maybeSaveCache,
  getCached,
  validateCache,
  Cache, emptyCache, deleteFromCache,
  moduleToFile,
  packageDir, packageSuffix, packageTxtSuffix,
  mhsVersion,
  getMhsDir,
  openFilePath,
  ) where
import Prelude(); import MHSPrelude
import Data.Char
import Data.List
import Data.Maybe
import Data.Version
import System.Directory
import System.Environment
import System.FilePath
import System.IO
import System.IO.MD5
import System.IO.Serialize
import System.IO.TimeMilli
import System.Process
import MicroHs.Abstract
import MicroHs.AbstractESC
import MicroHs.Builtin
import MicroHs.CompileCache
import MicroHs.CodeGen (lowerStrings, lowerOurosPatternFailures)
import MicroHs.Desugar
import MicroHs.Exp
import MicroHs.Expr
import MicroHs.Flags
import MicroHs.Ident
import qualified MicroHs.IdentMap as M
import MicroHs.List
import MicroHs.MRnf
import MicroHs.Package
import MicroHs.Parse
import qualified MicroHs.State as S
import MicroHs.StateIO
import MicroHs.SymTab
import MicroHs.TypeCheck
import Compat
import MicroHs.Instances() -- for ghc
import Paths_MicroHs(version, getDataDir)

mhsVersion :: String
mhsVersion = showVersion version

-- Cached module bodies already contain ESCs.  Keep the two abstraction
-- policies, and Ouros dictionary/literal lowering versus native output,
-- separate.  Invalidate pre-optimisation Ouros cache entries.
mhsCacheName :: Flags -> FilePath
mhsCacheName flags
  | isOurosRomOutput flags = ".mhscache-esc-cut-ouros-dict-v2" ++
      (if fullLaziness flags then "-full-laziness" else "-compact-v3") ++
      (if useTicks flags then "-ticks" else "")
  | fullLaziness flags = ".mhscache-esc-cut-full-laziness"
  | otherwise          = ".mhscache-esc-cut-compact-v3"

type Time = Int

type CM a = StateIO Cache a

-----------------

-- Compile the module with the given name, starting with the given cache.
-- Return the "compiled module" and the resulting cache.
compileCacheTop :: Flags -> IdentModule -> Cache -> IO ((IdentModule, [(Ident, Exp)]), Symbols, Cache)
compileCacheTop flags mn ch = do
  res@((_, ds), _, _) <- compile flags mn ch
  when (verbosityGT flags 4) $
    putStrLn $ "combinators:\n" ++ showLDefs ds
  return res

compileMany :: Flags -> [IdentModule] -> Cache -> IO Cache
compileMany flags mns ach = snd <$> runStateIO (mapM_ (compileModuleCached flags False ImpNormal) mns) ach

getCached :: Flags -> IO Cache
getCached flags | not (readCache flags) = return emptyCache
getCached flags = do
  mcash <- loadCached (mhsCacheName flags)
  case mcash of
    Nothing ->
      return emptyCache
    Just cash -> do
      when (loading flags || verbosityGT flags 0) $
        putStrLn $ "Loading saved cache " ++ show (mhsCacheName flags)
      validateCache flags cash

maybeSaveCache :: Flags -> Cache -> IO ()
maybeSaveCache flags cash =
  when (writeCache flags) $ do
    when (verbosityGT flags 0) $
      putStrLn $ "Saving cache " ++ show (mhsCacheName flags)
    -- This causes all kinds of chaos, probably because there
    -- will be equality tests of unevaluated thunks.
    -- () <- seq (rnfNoErr cash) (return ())
    saveCache (mhsCacheName flags) cash

compile :: Flags -> IdentModule -> Cache -> IO ((IdentModule, [LDef]), Symbols, Cache)
compile flags nm ach = do
  let wrapRoot = isOurosRomOutput flags
      -- A cached module contains ordinary (unwrapped) definitions.  Recheck
      -- the entry module so its inferred main type is available when emitting
      -- an Ouros ROM, including with -CR/-CW; dependencies remain cached.
      ach' = if wrapRoot then deleteFromCache nm ach else ach
      comp = do
--XXX        modify $ addBoot $ mkIdent "Control.Exception.Internal"      -- the compiler generates references to this module
        r <- compileModuleCached flags wrapRoot ImpNormal nm
        let loadBoots = do
              bs <- gets getBoots
              case bs of
                [] -> return ()
                bmn:_ -> do
                  when (verbosityGT flags 0) $
                    liftIO $ putStrLn $ "compiling used boot module " ++ showIdent bmn
                  _ <- compileModuleCached flags False ImpNormal bmn
                  loadBoots
        loadBoots
        loadDependencies flags
        return r
  ((cm, syms, t), ch) <- runStateIO comp ach'
  when (verbosityGT flags 0) $
    putStrLn $ "total import time     " ++ padLeft 6 (show t) ++ "ms"
  let cachedDefs = concatMap tBindingsOf $ cachedModules ch
      -- Only the executable entry point receives the synthetic World.
      -- Keep the cached copy untouched for imports and other targets.
      mainName = qualIdent (tModuleName cm) (mkIdent "main")
      rootMain = lookup mainName (tBindingsOf cm)
      finalDefs = if wrapRoot then
                    [ (i, if i == mainName then fromMaybe e rootMain else e)
                    | (i, e) <- cachedDefs ]
                  else cachedDefs
  return ((tModuleName cm, finalDefs), syms, ch)

-- ROM outputs use the Ouros calling convention, not MicroHs's native IO.
-- The debug image follows the same convention as the Rust/Scala ROMs.
isOurosRomOutput :: Flags -> Bool
isOurosRomOutput flags = not (runIt flags) &&
  any (`isSuffixOf` output flags) [".rs", ".scala", ".dbg"]

-- Look at the *checked* type, not the body or a guessed signature.
-- 'IO' can come from Ouros.IO or be re-exported by NanoPrelude.
-- The result type is deliberately unrestricted: IO a for any a.
isIOType :: EType -> Bool
isIOType (EForall _ _ t) = isIOType t
isIOType (ESign t _) = isIOType t
isIOType (EApp (EVar tyCon) _) = unQualIdent tyCon == mkIdent "IO"
isIOType _ = False

isIOMain :: Ident -> TModule [EDef] -> Bool
isIOMain mainName tm =
  any isMainSign (tBindingsOf tm)
  where
    isMainSign (Sign names ty) = any ((== mainName) . unQualIdent) names && isIOType ty
    isMainSign _ = False

-- Compile a module with the given name.
-- If the module has already been compiled, return the cached result.
-- If the module has not been compiled, first try to find a source file.
-- If there is no source file, try loading a package.
compileModuleCached :: Flags -> Bool -> ImpType -> IdentModule -> CM (TModule [LDef], Symbols, Time)
compileModuleCached flags wrapRoot impt mn = do
  cash <- get
  case lookupCache mn cash of
    Nothing ->
      case impt of
        ImpBoot -> compileBootModule flags mn
        ImpNormal -> do
          when (verbosityGT flags 1) $ do
            ms <- gets getWorking
            putStrLnInd $ "[from " ++ head (map showIdent ms ++ ["-"]) ++ "]"
            putStrInd $ "importing " ++ showIdent mn
          mres <- liftIO (readModulePath flags ".hs" mn)
          case mres of
            Nothing -> do
              (fn, res) <- findPkgModule flags mn
              liftIO $ when (verbosityGT flags 1) $ do
                when (verbosityGT flags 2) $
                  putStrLn $ " (" ++ show fn ++ ")"
                putStrLn ""
              return res
            Just (pathfn, file) -> do
              liftIO $ when (verbosityGT flags 1) $ do
                when (verbosityGT flags 2) $
                  putStrLn $ " (" ++ show pathfn ++ ")"
                putStrLn ""
              modify $ addWorking mn
              compileModule flags wrapRoot ImpNormal mn pathfn file
    Just tm -> do
      when (verbosityGT flags 1) $
        putStrLnInd $ "importing cached " ++ showIdent mn
      return (tm, noSymbols, 0)

putStrLnInd :: String -> CM ()
putStrLnInd msg = do
  ms <- gets getWorking
  liftIO $ putStrLn $ map (const ' ') ms ++ msg

putStrInd :: String -> CM ()
putStrInd msg = do
  ms <- gets getWorking
  liftIO $ putStr $ map (const ' ') ms ++ msg

noSymbols :: Symbols
noSymbols = (stEmpty, stEmpty)

compileBootModule :: Flags -> IdentModule -> CM (TModule [LDef], Symbols, Time)
compileBootModule flags mn = do
  when (verbosityGT flags 0) $
    putStrLnInd $ "importing boot " ++ showIdent mn
  mres <- liftIO (readModulePath flags ".hs-boot" mn)
  case mres of
    Nothing -> error $ "boot module not found: " ++ showIdent mn
    Just (pathfn, file) -> do
      modify $ addBoot mn
      compileModule flags False ImpBoot mn pathfn file

compileModule :: Flags -> Bool -> ImpType -> IdentModule -> FilePath -> String -> CM (TModule [LDef], Symbols, Time)
compileModule flags wrapRoot impt mn pathfn file = do
  t1 <- liftIO getTimeMilli
  mchksum <- liftIO (md5File pathfn)  -- XXX there is a small gap between reading and computing the checksum.
  let chksum :: MD5CheckSum
      chksum = fromMaybe undefined mchksum
  when (verbosityGT flags 4) $
    liftIO $ putStrLn $ "parsing: " ++ pathfn
  let pmdl = parseDie pTop pathfn file
  when (verbosityGT flags 4) $
    liftIO $ putStrLn $ "parsed:\n" ++ show pmdl
  let mdl@(EModule mnn _ defs) = addPreludeImport pmdl
  
  -- liftIO $ putStrLn $ showEModule mdl
  -- liftIO $ putStrLn $ showEDefs defs
  -- TODO: skip test when mn is a file name
  when (isNothing (getFileName mn) && mn /= mnn) $
    error $ "module name does not agree with file name: " ++ showIdent mn ++ " " ++ showIdent mnn
  let
    specs = [ s | Import s <- defs ]
    imported = [ (boot, m) | ImportSpec boot _ m _ _ <- specs ]
  t2 <- liftIO getTimeMilli
  (impMdls, _, tImps) <- fmap unzip3 $ mapM (uncurry $ compileModuleCached flags False) imported

  t3 <- liftIO getTimeMilli
  glob <- gets getCacheTables
  let
    (tmdl, glob', syms) = typeCheck glob impt (zip specs impMdls) mdl
  modify $ setCacheTables glob'
  when (verbosityGT flags 3) $
    liftIO $ putStrLn $ "type checked:\n" ++ showTModule showEDefs tmdl ++ "-----\n"
  () <- when False $ do               -- Always forcing is slower.  Maybe add a flag?
          mrnf tmdl `seq` return ()
  cash <- get
  let
    -- Dictionary elimination must precede Scott case encoding: otherwise
    -- solved local evidence can be captured and passed to both case arms.
    raw = desugar flags tmdl
    forOuros e = if isOurosRomOutput flags
                    then lowerStrings (lowerOurosPatternFailures e)
                    else e
    arities = M.fromList [(i, ar) | (i, e) <- tBindingsOf raw ++
                          concatMap tBindingsOf (cachedModules cash),
                          Just ar <- [knownArity e]]
    abstractEsc = compileEscWithArities (fullLaziness flags) arities
    candidates = if isOurosRomOutput flags && not (useTicks flags)
                   then nanoConcreteMethods glob' else []
    -- Imported selectors/instances are already in ESC form.  Only build
    -- a preliminary image of this module if it owns a candidate definition
    -- (normally NanoPrelude itself); ordinary clients desugar just once.
    owns (sel, d) = any ((== tModuleName tmdl) . qualOf) [sel, d]
    localDefs = if any owns candidates
                   then [(i, abstractEsc (forOuros e)) | (i, e) <- tBindingsOf raw]
                   else []
    knownDefs = M.fromList
      (localDefs ++ concatMap tBindingsOf (cachedModules cash))
    (rules, helpers) = nanoMethodRules (tModuleName tmdl) knownDefs candidates
    dmdl = if null rules then raw else
             desugar flags (setBindings tmdl (specialiseNanoMethods rules (tBindingsOf tmdl)))
    used = concatMap (freeVars . snd) (tBindingsOf dmdl)
    desugared = tBindingsOf dmdl ++ filter ((`elem` used) . fst) helpers
    mainName = qualIdent (tModuleName tmdl) (mkIdent "main")
    wrapMain = wrapRoot && isIOMain (mkIdent "main") tmdl
  () <- return $ rnfErr $ tBindingsOf dmdl
  t4 <- liftIO getTimeMilli
  -- liftIO $ putStrLn $ "desugared:\n" ++ show (tBindingsOf dmdl) -- show lambda terms
  let
    -- Apply the initial World to the body of main, rather than generating
    -- a second entry function.  This happens after type checking/desugaring
    -- and before combinator abstraction.
    wrapped = [ (i, if wrapMain && i == mainName
                       then App (forOuros e) (Lit (LInt 1993))
                       else forOuros e)
              | (i, e) <- desugared ]
    scGraphs = [ (i, abstractEsc e) | (i, e) <- wrapped ]
    -- The cache must retain the original meaning of main.  In particular,
    -- ordinary .comb/C builds must not inherit the Ouros World argument.
    cacheGraphs = if wrapMain
                    then zipWith (\(i, e) (_, ce) ->
                           (i, if i == mainName then abstractEsc (forOuros e) else ce)) desugared scGraphs
                    else scGraphs
  let
    cmdl = setBindings dmdl scGraphs
    cacheCmdl = setBindings dmdl cacheGraphs
  () <- return $ rnfErr $ tBindingsOf cmdl  -- This makes execution slower, but speeds up GC
--  () <- return $ rnfErr syms same for this, but worse total time
  t5 <- liftIO getTimeMilli

  let tParse = t2 - t1
      tTCDesug = t4 - t3
      tAbstract = t5 - t4
      tThis = tParse + tTCDesug + tAbstract
      tImp = sum tImps

  when (verbosityGT flags 4) $ do
    when (not (null candidates)) $
      liftIO $ putStrLn $ "static NanoPrelude selections: " ++ show (length rules) ++
                         "/" ++ show (length candidates)
    liftIO $ putStrLn $ "desugared:\n" ++ showTModule showLDefs (setBindings dmdl desugared)
  when (verbosityGT flags 0) $
    putStrLnInd $ "importing done " ++ showIdent mn ++ ", " ++ show tThis ++
            "ms (" ++ show tParse ++ " + " ++ show tTCDesug ++ " + " ++ show tAbstract ++ ")"
  when (loading flags && mn /= mkIdent "Interactive" && not (verbosityGT flags 0)) $
    liftIO $ putStrLn $ "loaded " ++ showIdent mn

  case impt of
    ImpNormal -> modify $ workToDone (cacheCmdl, map snd imported, chksum)
    ImpBoot   -> return ()

  return (cmdl, syms, tThis + tImp)

-- Resolve a known selector applied to a known dictionary, using the actual
-- compiled definitions (including imported/cached modules).  The only
-- reductions performed here are finite, fuel-bounded ESC applications and
-- global indirections.  No arithmetic or user-program evaluation is done.
-- A failed attempt simply leaves ordinary dictionary passing intact.
--
-- A static primitive becomes a literal; a static non-primitive function
-- gets a shared, compiler-generated helper.  Never copy a reducible capture
-- into a new closure.  Superclass evidence may become another known dict.
nanoMethodRules :: IdentModule -> M.Map Exp -> [(Ident, Ident)]
                -> ([((Ident, Ident), Expr)], [LDef])
nanoMethodRules mn defs candidates = (map fst selected, concatMap snd selected)
  where
    dicts = nub (map snd candidates)
    selected = mapMaybe one (zip [0::Int ..] candidates)
    one (n, key@(sel, d)) = do
      value <- reduce 128 (App (Var sel) (Var d))
      case value of
        Var i | i `elem` dicts -> return ((key, EVar i), [])
        Lit (LPrim op) -> return ((key, ELit noSLoc (LPrim op)), [])
        Esc 1 (Arg 0) -> return ((key, ELit noSLoc (LPrim "I")), [])
        _ | staticFunction value ->
              let helper = qualIdent mn (mkIdent ("$ourosNumeric$" ++ show n))
              in return ((key, EVar helper), [(helper, value)])
          | otherwise -> Nothing

    reduce :: Int -> Exp -> Maybe Exp
    reduce fuel e
      | fuel <= 0 = Nothing
      | otherwise = case spine e of
          (Var i, []) | i `elem` dicts -> Just e
          (Var i, as) -> do
            body <- M.lookup i defs
            reduce (fuel - 1) (apps body as)
          (Sc ar p is, as) -> reduce (fuel - 1) (apps (scToEsc (Sc ar p is)) as)
          (Esc ar body, as)
            | ar < 0 -> Nothing
            | length as >= ar ->
                let (actual, rest) = splitAt ar as
                    inst (Arg j) = actual !! j
                    inst x = x
                in if all (\j -> j >= 0 && j < ar) (pullout body)
                     then reduce (fuel - 1) (apps (mapExpOnArg inst body) rest)
                     else Nothing
            | otherwise -> Just e
          (Lit (LPrim _), as) | null as || cheapPap e -> Just e
          _ -> Nothing

    staticFunction e = all (elem '.' . unIdent) (freeVars e) &&
      case spine e of
        (Esc ar _, as) -> length as < ar && all staticCapture as
        _ -> cheapPap e
    staticCapture (Var _) = True
    staticCapture (Lit _) = True
    staticCapture (Esc _ _) = True
    -- A known PAP of atoms is already in WHNF: sharing its application
    -- cell is not sharing a computation.  Reuse the backend's existing
    -- conservative test, including its exclusions for seq, Y and I/O.
    staticCapture e = cheapPap e

-- Type checking introduces local, zero-argument evidence bindings named
-- dict$N.  Propagate only evidence that demonstrably denotes a concrete
-- instance; dictionary parameters (adict$N) and general user lets are not
-- specialised.  Rewriting the checked tree keeps evidence out of Scott
-- case-arm argument lists and is independent of ESC abstraction policy.
specialiseNanoMethods :: [((Ident, Ident), Expr)] -> [EDef] -> [EDef]
specialiseNanoMethods rules = map (def M.empty)
  where
    dicts = nub [d | ((_, d), _) <- rules]
    hide env ids = foldr M.delete env ids
    evidence env e = case e of
      EVar i -> case M.lookup i env of
        Just d -> Just d
        Nothing | i `elem` dicts -> Just i
                | otherwise -> Nothing
      EApp (EVar sel) a -> do
        d <- evidence env a
        case lookup (sel, d) rules of
          Just (EVar d') | d' `elem` dicts -> Just d'
          _ -> Nothing
      _ -> Nothing

    -- Local bindings are recursive, so resolve chains of evidence aliases
    -- to a fixed point.  Each pass adds a binding or terminates; no cycles
    -- of unknown evidence can be accidentally treated as concrete.
    bindEnv env bs = close (hide env (getBindsVars bs))
      where
        aliases = [(i, e) | Fcn i [Eqn [] (EAlts [([], e)] [])] <- bs,
                            "dict$" `isPrefixOf` unIdent i]
        add m (i, e) = case M.lookup i m of
          Just _ -> m
          Nothing -> case evidence m e of
            Just d -> M.insert i d m
            Nothing -> m
        close m = let m' = foldl add m aliases
                  in if M.size m' == M.size m then m' else close m'

    def env (Fcn i qs) = Fcn i (map (eqn env) qs)
    def env (PatBind p e) = PatBind (pat env p) (expr env e)
    def _ d = d
    eqn env (Eqn ps as) =
      Eqn (map (pat env) ps) (alts (hide env (concatMap patVars ps)) as)
    alts env (EAlts as bs) =
      let env' = bindEnv env bs
      in EAlts (map (alt env') as) (map (def env') bs)
    alt env (ss, e) = let (env', ss') = stmts env ss in (ss', expr env' e)
    stmts env [] = (env, [])
    stmts env (s:ss) =
      let (env', s') = case s of
            SBind p e -> (hide env (patVars p), SBind (pat env p) (expr env e))
            SThen e -> (env, SThen (expr env e))
            SLet bs -> let en = bindEnv env bs in (en, SLet (map (def en) bs))
          (end, ss') = stmts env' ss
      in (end, s':ss')
    arm env (p, as) = (pat env p, alts (hide env (patVars p)) as)
    pat env p = case p of
      EViewPat e q -> EViewPat (expr env e) (pat env q)
      EApp f a -> EApp (pat env f) (pat env a)
      EAt i q -> EAt i (pat env q)
      ELazy b q -> ELazy b (pat env q)
      ETuple ps -> ETuple (map (pat env) ps)
      EListish (LList ps) -> EListish (LList (map (pat env) ps))
      EOr ps -> EOr (map (pat env) ps)
      EParen q -> EParen (pat env q)
      ESign q t -> ESign (pat env q) t
      _ -> p

    expr env e = case e of
      EVar i -> maybe e EVar (M.lookup i env)
      EApp f a -> apply (expr env f) (expr env a)
      ELam loc qs -> ELam loc (map (eqn env) qs)
      ECase a as -> ECase (expr env a) (map (arm env) as)
      ELet bs a -> let env' = bindEnv env bs
                   in ELet (map (def env') bs) (expr env' a)
      EIf c t f -> EIf (expr env c) (expr env t) (expr env f)
      EMultiIf as -> EMultiIf (alts env as)
      ETuple es -> ETuple (map (expr env) es)
      EListish (LList es) -> EListish (LList (map (expr env) es))
      EListish (LCompr a ss) -> let (env', ss') = stmts env ss
                               in EListish (LCompr (expr env' a) ss')
      EListish (LFrom a) -> EListish (LFrom (expr env a))
      EListish (LFromTo a b) -> EListish (LFromTo (expr env a) (expr env b))
      EListish (LFromThen a b) -> EListish (LFromThen (expr env a) (expr env b))
      EListish (LFromThenTo a b c) -> EListish (LFromThenTo (expr env a) (expr env b) (expr env c))
      EDo m ss -> EDo m (snd (stmts env ss))
      EParen a -> EParen (expr env a)
      ESign a t -> ESign (expr env a) t
      EUpdate a fs -> EUpdate (expr env a) (map (field env) fs)
      _ -> e
    field env (EField is e) = EField is (expr env e)
    field _ f = f

    apply (EVar sel) (EVar d) | Just replacement <- lookup (sel, d) rules = replacement
    -- Eliminate the identity fromInt method for Int, including literals
    -- whose type was fixed only when constraint solving finished.
    apply (ELit _ (LPrim "I")) a = a
    apply f a = EApp f a

addPreludeImport :: EModule -> EModule
addPreludeImport (EModule mn es ds) =
  EModule mn es ds'
  where ds' = ps' ++ nps
        (ps, nps) = partition isImportPrelude ds
        isImportPrelude (Import (ImportSpec _ _ i _ _)) = i == idPrelude
        isImportPrelude _ = False
        idPrelude = mkIdent "Prelude"
        idBuiltin = mkIdent "Mhs.Builtin"
        idB = mkIdent builtinMdl
        iblt = Import $ ImportSpec ImpNormal True idBuiltin (Just idB) Nothing
        ps' =
          case ps of
            [] -> [Import $ ImportSpec ImpNormal False idPrelude Nothing Nothing,      -- no Prelude imports, so add 'import Prelude'
                   iblt]                                                               -- and 'import Mhs.Builtin as @B'
            [Import (ImportSpec ImpNormal False _ Nothing (Just (False, [])))] -> []   -- exactly 'import Prelude()', so import nothing
            _ -> iblt : ps                                                             -- keep the given Prelude imports, add Builtin

-------------------------------------------

validateCache :: Flags -> Cache -> IO Cache
validateCache flags acash = execStateIO (mapM_ (validate . fst) fdeps) acash
  where
    fdeps = getImportDeps acash                           -- forwards dependencies
    deps = invertGraph fdeps                              -- backwards dependencies
    invalidate :: IdentModule -> CM ()
    invalidate mn = do
      b <- gets $ isJust . lookupCache mn
      when b $ do
        -- It's still in the cache, so invalidate it, and all modules that import it
        when (verbosityGT flags 1) $
          liftIO $ putStrLn $ "invalidate cached " ++ show mn
        modify (deleteFromCache mn)
        mapM_ invalidate $ fromMaybe [] $ M.lookup mn deps
    validate :: IdentModule -> CM ()
    validate mn = do
      cash <- get
      case lookupCacheChksum mn cash of
        Nothing -> return () -- no longer in the cache, so just ignore.
        Just chksum -> do
          mhdl <- liftIO $ findModulePath flags ".hs" mn
          case mhdl of
            Nothing ->
              -- Cannot find module, so invalidate it
              invalidate mn
            Just (_, h) -> do
              cs <- liftIO $ md5Handle h
              liftIO $ hClose h
              when (cs /= chksum) $
                -- bad checksum, invalidate module
                invalidate mn

-- Take a graph in adjencency list form and reverse all the arrow.
-- Used to invert the import graph.
invertGraph :: [(IdentModule, [IdentModule])] -> M.Map [IdentModule]
invertGraph = foldr ins M.empty
  where
    ins :: (IdentModule, [IdentModule]) -> M.Map [IdentModule] -> M.Map [IdentModule]
    ins (m, ms) g = foldr (\ n -> M.insertWith (++) n [m]) g ms

------------------

-- Is the module name actually a file name?
getFileName :: IdentModule -> Maybe String
getFileName m | ".hs" `isSuffixOf` s = Just s
              | otherwise = Nothing
  where s = unIdent m

readModulePath :: Flags -> String -> IdentModule -> IO (Maybe (FilePath, String))
readModulePath flags suf mn | Just fn <- getFileName mn = do
  mh <- openFileM fn ReadMode
  case mh of
    Nothing -> errorMessage (getSLoc mn) $ "File not found: " ++ show fn
    Just h -> readRest fn h

                            | otherwise = do
  mh <- findModulePath flags suf mn
  case mh of
    Nothing -> do
      mhc <- findModulePath flags (suf ++ "c") mn  -- look for hsc file
      case mhc of
        Nothing -> return Nothing
        Just (_fn, _h) -> undefined  -- hsc2hs no implemented yet
    Just (fn, h) -> readRest fn h
  where readRest fn h = do
          hasCPP <- hasLangCPP fn
          file <-
            if hasCPP || doCPP flags then do
              hClose h
              runCPPTmp flags fn
            else
              hGetContents h
          return (Just (fn, file))

-- Check if the file contains {-# LANGUAGE ... CPP ... #-}
-- XXX This is pretty hacky and not really correct.
hasLangCPP :: FilePath -> IO Bool
hasLangCPP fn = do
  let scanFor _ [] = False
      scanFor s ('{':'-':'#':cs) = scanFor' s cs
      scanFor _ ('m':'o':'d':'u':'l':'e':_) = False
      scanFor s (_:cs) = scanFor s cs
      scanFor' _ [] = False
      scanFor' s ('#':'-':'}':cs) = scanFor s cs
      scanFor' s (' ':cs) | s `isPrefixOf` cs = True
      scanFor' s (_:cs) = scanFor' s cs
  scanFor "cpp" . map toLower <$> readFile fn

moduleToFile :: IdentModule -> FilePath
moduleToFile mn = map (\ c -> if c == '.' then pathSeparator else c) (unIdent mn)

findModulePath :: Flags -> String -> IdentModule -> IO (Maybe (FilePath, Handle))
findModulePath flags suf mn = do
  let
    fn = moduleToFile mn <.> suf
  openFilePath (paths flags) fn

openFilePath :: [FilePath] -> FilePath -> IO (Maybe (FilePath, Handle))
openFilePath adirs fileName =
  case adirs of
    [] -> return Nothing
    dir:dirs -> do
      let
        path = dir </> fileName
      mh <- openFileM path ReadMode
      case mh of
        Nothing -> openFilePath dirs fileName -- If opening failed, try the next directory
        Just hdl -> return (Just (path, hdl))

runCPPTmp :: Flags -> FilePath -> IO String
runCPPTmp flags infile = do
  (fn, h) <- openTmpFile "mhscpp.hs"
  runCPP flags infile fn
  file <- hGetContents h
  removeFile fn
  return file

mhsDefines :: [String]
mhsDefines =
  [ "-D__MHS__"                                 -- We are MHS
  ]

runCPP :: Flags -> FilePath -> FilePath -> IO ()
runCPP flags infile outfile = do
  mcpphs <- lookupEnv "MHSCPPHS"
  datadir <- getMhsDir
  let cpphs = fromMaybe "cpphs" mcpphs
      mhsIncludes = ["-I" ++ datadir </> "src/runtime"]
      args = mhsDefines ++ mhsIncludes ++ map quote (cppArgs flags)
      cmd = cpphs ++ " --strip " ++ unwords args ++ " " ++ infile ++ " -O" ++ outfile
      quote s = "'" ++ s ++ "'"
  when (verbosityGT flags 1) $
    putStrLn $ "Run cpphs: " ++ show cmd
  callCommand cmd

packageDir :: String
packageDir = "packages"
packageSuffix :: String
packageSuffix = ".pkg"
packageTxtSuffix :: String
packageTxtSuffix = ".txt"

-- Find the module mn in the package path, and return it's contents.
findPkgModule :: Flags -> IdentModule -> CM (FilePath, (TModule [LDef], Symbols, Time))
findPkgModule flags mn = do
  t0 <- liftIO getTimeMilli
  let fn = moduleToFile mn <.> packageTxtSuffix
  mres <- liftIO $ openFilePath (pkgPath flags) fn
  case mres of
    Just (pfn, hdl) -> do
      -- liftIO $ putStrLn $ "findPkgModule " ++ pfn
      pkg <- liftIO $ hGetContents hdl  -- this closes the handle
      let dir = take (length pfn - length fn) pfn  -- directory where the file was found
      loadPkg flags (dir ++ packageDir </> pkg)
      cash <- get
      case lookupCache mn cash of
        Nothing -> error $ "package does not contain module " ++ pkg ++ " " ++ showIdent mn
        Just t -> do
          t1 <- liftIO getTimeMilli
          return (pfn, (t, noSymbols, t1 - t0))
    Nothing ->
      errorMessage (getSLoc mn) $
        "Module not found: " ++ show mn ++
        "\nsearch path=" ++ show (paths flags) ++
        "\npackage path=" ++ show (pkgPath flags)

loadPkg :: Flags -> FilePath -> CM ()
loadPkg flags fn = do
  when (loading flags || verbosityGT flags 0) $
    liftIO $ putStrLn $ "Loading package " ++ fn
  pkg <- liftIO $ readSerialized fn
  when (pkgCompiler pkg /= mhsVersion) $
    error $ "Package compile version mismatch: file=" ++ fn ++ ", package=" ++ pkgCompiler pkg ++ ", compiler=" ++ mhsVersion
  modify $ addPackage fn pkg

-- XXX add function to find&load package from package name

-- Load all packages that we depend on, but that are not already loaded.
loadDependencies :: Flags -> CM ()
loadDependencies flags = do
  loadedPkgs <- gets getPkgs
  let deps = concatMap pkgDepends loadedPkgs
      loaded = map pkgName loadedPkgs
      deps' = [ p | (p, _v) <- deps, p `notElem` loaded ]
  if null deps' then
    return ()
   else do
    mapM_ (loadDeps flags) deps'
    loadDependencies flags  -- loadDeps can add new dependencies

loadDeps :: Flags -> IdentPackage -> CM ()
loadDeps flags pid = do
  mres <- liftIO $ openFilePath (pkgPath flags) (packageDir </> unIdent pid <.> packageSuffix)
  case mres of
    Nothing -> error $ "Cannot find package " ++ showIdent pid
    Just (pfn, hdl) -> do
      liftIO $ hClose hdl
      loadPkg flags pfn

getMhsDir :: IO FilePath
getMhsDir = do
  md <- lookupEnv "MHSDIR"
  case md of
    Just d -> return d
    Nothing -> getDataDir
