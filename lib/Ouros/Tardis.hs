-- Pure bidirectional State, adapted for Ouros / NanoPrelude.
-- Backward state travels from later computations to earlier ones;
-- forward state travels in the usual direction.
--
-- There is deliberately no IO or monad transformer here.  In particular,
-- avoid forcing future-state values before the pure run has completed.
module Ouros.Tardis
  ( Tardis, runTardis, evalTardis, execTardis
  , getPast, getFuture, sendFuture, sendPast
  , modifyForwards, modifyBackwards
  ) where

import Prelude()
import Ouros.Monad

-- Inputs:  (backward state from the future, forward state from the past)
-- Outputs: (backward state to the past, forward state to the future)
newtype Tardis bw fw a = Tardis ((bw, fw) -> (a, (bw, fw)))

runTardis :: Tardis bw fw a -> (bw, fw) -> (a, (bw, fw))
runTardis (Tardis f) = f

evalTardis :: Tardis bw fw a -> (bw, fw) -> a
evalTardis action states =
  case runTardis action states of
    (value, _) -> value

execTardis :: Tardis bw fw a -> (bw, fw) -> (bw, fw)
execTardis action states =
  case runTardis action states of
    (_, states') -> states'

instance Monad (Tardis bw fw) where
  return x = Tardis (\states -> (x, states))

  (Tardis first) >>= k = Tardis (\(bw2, fw0) ->
    -- This is a *recursive lazy let*: the backward state flowing into
    -- 'first' comes from the later computation.  Do NOT use strict 'case'
    -- matches or 'seq' on these intermediate states.
    let (a, (bw0, fw1)) = first (bw1, fw0)
        (b, (bw1, fw2)) = runTardis (k a) (bw2, fw1)
    in (b, (bw0, fw2)))

-- Read state supplied by earlier / later actions, respectively.
getPast :: Tardis bw fw fw
getPast = Tardis (\(bw, fw) -> (fw, (bw, fw)))

getFuture :: Tardis bw fw bw
getFuture = Tardis (\(bw, fw) -> (bw, (bw, fw)))

-- Write state for following / preceding actions, respectively.
sendFuture :: fw -> Tardis bw fw ()
sendFuture fw = Tardis (\(bw, _) -> ((), (bw, fw)))

sendPast :: bw -> Tardis bw fw ()
sendPast bw = Tardis (\(_, fw) -> ((), (bw, fw)))

modifyForwards :: (fw -> fw) -> Tardis bw fw ()
modifyForwards f = Tardis (\(bw, fw) -> ((), (bw, f fw)))

-- This MUST modify the backward state directly, rather than using
-- 'getFuture >>= sendPast . f'.  The latter asks for its own output,
-- creating a circular dependency and usually diverging.
modifyBackwards :: (bw -> bw) -> Tardis bw fw ()
modifyBackwards f = Tardis (\(bw, fw) -> ((), (f bw, fw)))
