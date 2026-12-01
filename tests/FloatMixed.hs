module FloatMixed where
import Prelude()
import NanoPrelude

-- Same class-polymorphic definitions, instantiated at both types.
add :: Num a => a -> a -> a
add x y = x + y

increment :: Num a => a -> a
increment x = x + 1

arith :: Num a => a -> a -> a
arith x y = (x + y) * (x - y) / y

ordered :: Ord a => a -> a -> Bool
ordered x y = x < y && x <= y && y > x && y >= x && x /= y

main :: Int
main =
  if add (2 :: Int) 3 == 5 &&
     arith (8 :: Int) 2 == 30 &&
     ordered (1 :: Int) 2 &&
     add 1.5 2.25 == 3.75 &&
     increment (2.5 :: Float) == 3.5 &&
     arith (5.0 :: Float) 2.0 == 10.5 &&
     ordered (1.25 :: Float) 2.5 &&
     negate (1.5 :: Float) == (-1.5) &&
     (fromInt (3 :: Int) :: Float) == 3.0
    then 1 else 0
