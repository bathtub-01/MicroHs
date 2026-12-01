module IntOnly where
import Prelude()
import NanoPrelude

fib n = if n <= 1 then n else fib (n - 1) + fib (n - 2)

-- Deliberately unannotated: must default to Int, not a dictionary function.
main = fib 10
