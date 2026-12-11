module FibPar where

import Prelude()
import NanoPrelude

-- No inter-core sparks below the threshold.
fibSeq :: Int -> Int
fibSeq n =
  if n <= 1
     then 1
     else fibSeq (n - 1) + fibSeq (n - 2)

fib :: Int -> Int
fib n =
  if n <= 10
     then fibSeq n
     else let a = fib (n - 1)
              b = fib (n - 2)
          in par a (seq b (a + b))

main :: Int
main = fib 20
