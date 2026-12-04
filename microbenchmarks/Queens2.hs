module Queens2 where

import Prelude()
import NanoPrelude

one :: (a -> Bool) -> [a] -> [a]
one p [] = []
one p (x : xs) = if p x then [x] else one p xs

l :: Int
l = 0::Int
r :: Int
r = 1::Int
d :: Int
d = 2::Int

eq :: Int -> Int -> Bool
eq x y = x == y

left :: [[Int]] -> [[Int]]
left  xs = map (one (eq l)) (tail xs)
right :: [[Int]] -> [[Int]]
right xs = [] : map (one (eq r)) xs
down :: [[Int]] -> [[Int]]
down  xs = map (one (eq d)) xs

merge :: [[a]] -> [[a]] -> [[a]]
merge [] ys = []
merge (x : xs) [] = x : xs
merge (x : xs) (y : ys) = (x ++ y) : merge xs ys

next :: [[Int]] -> [[Int]]
next mask = merge (merge (down mask) (left mask)) (right mask)

fill :: [[Int]] -> [[[Int]]]
fill [] = []
fill (x : xs) = (lrd x xs) ++ (map ((:) x) (fill xs))

lrd :: [Int] -> [[Int]] -> [[[Int]]]
lrd [] ys = [[l,r,d] : ys]
lrd (x : xs) ys = []

solve :: Int -> [[Int]] -> [[[[Int]]]]
solve n mask =
  if n == 0
    then [[]]
    else concatMap (sol (n - 1)) (fill mask)

sol :: Int -> [[Int]] -> [[[[Int]]]]
sol n row = map ((:) row) (solve n (next row))

nqueens :: Int -> Int
nqueens n = length (solve n (replicate n []))

-- Small main
main :: Int
main = nqueens 5

-- Large main
-- main = nqueens 11
