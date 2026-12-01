module BadMixedTypes where
import Prelude()
import NanoPrelude

main :: Int
main = (1 :: Int) + (2.5 :: Float)
