-- A small, pure, forward State monad for NanoPrelude.
-- No Functor/Applicative superclass or external package is required.
module Ouros.State
  ( State, runState, evalState, execState, get, put, modify
  ) where

import Prelude()
import Ouros.Monad

newtype State s a = State (s -> (a, s))

runState :: State s a -> s -> (a, s)
runState (State f) = f

evalState :: State s a -> s -> a
evalState state initial =
  case runState state initial of
    (value, _) -> value

execState :: State s a -> s -> s
execState state initial =
  case runState state initial of
    (_, final) -> final

instance Monad (State s) where
  return x = State (\s -> (x, s))

  (State step) >>= k = State (\s ->
    let (x, s') = step s
    in runState (k x) s')

get :: State s s
get = State (\s -> (s, s))

put :: s -> State s ()
put s = State (\_ -> ((), s))

modify :: (s -> s) -> State s ()
modify f = State (\s -> ((), f s))
