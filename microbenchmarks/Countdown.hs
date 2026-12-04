module Countdown where

import Prelude()
import NanoPrelude

data Op a =
    Add
  | Div
  | Mul
  | Sub
  | Val a
  | App (Op a) (Op a) (Op a)

valid :: Op Int -> Int -> Int -> Bool
valid Add x y  =  True
valid Sub x y  =  not (x <= y)
valid Mul x y  =  True
valid Div x y  =  mod x y == 0
valid _ _ _ = False

apply :: Op Int -> Int -> Int -> Int
apply Add x y  =  x + y
apply Sub x y  =  x - y
apply Mul x y  =  mul x y
apply Div x y  =  div x y
apply _ _ _ = 0

subs :: [a] -> [[a]]
subs []       = [[]]
subs (x : xs) = let yss = subs xs
    in yss ++ map ((:) x) yss

interleave :: a -> [a] -> [[a]]
interleave x []       =  [[x]]
interleave x (y : ys) =
  (x : y : ys) : map ((:) y) (interleave x ys)

perms :: [a] -> [[a]]
perms []       =  [[]]
perms (x : xs) =  concatMap (interleave x) (perms xs)

choices :: [a] -> [[a]]
choices xs  =  concatMap perms (subs xs)

split :: [a] -> [([a], [a])]
split [] = []
split (x : xs) =
  if null xs
    then []
    else ([x], xs) : map (cross (((:) x), id)) (split xs)

results :: [Int] -> [(Op Int, Int)]
results []       =  []
results (n : ns) =
  if null ns
    then [(Val n, n)]
    else concatMap combinedResults (split (n : ns))

combinedResults :: ([Int], [Int]) -> [(Op Int, Int)]
combinedResults (ls, rs)  = concatProdWith combine (results ls) (results rs)

concatProdWith :: (a -> b -> [c]) -> [a] -> [b] -> [c]
concatProdWith f []       ys = []
concatProdWith f (x : xs) ys = concatMap (f x) ys ++ concatProdWith f xs ys

combine :: (Op Int, Int) -> (Op Int, Int) -> [(Op Int, Int)]
combine (l, x) (r, y) =
  let ops = [Add, Sub, Mul, Div]
  in concatMap (combi l x r y) ops

combi :: Op Int -> Int -> Op Int -> Int -> Op Int -> [(Op Int, Int)]
combi l x r y o =
  if valid o x y
    then [(App o l r, apply o x y)]
    else []

solutions :: [Int] -> Int -> [Op Int]
solutions ns n = concatMap (solns n) (choices ns)

solns :: Int -> [Int] -> [Op Int]
solns n ns = let ems = results ns
             in preImage n (results ns)

preImage :: Int -> [(a, Int)] -> [a]
preImage n []             = []
preImage n ((e, m) : ems) =
  if m == n
    then e : preImage n ems
    else preImage n ems

mul :: Int -> Int -> Int
mul x n =
  if n == 1
    then x
    else case divMod n 2 of
           (d, m) -> mul (x + x) d + (if m == 0 then 0 else x)

cross :: (a -> b, c -> d) -> (a, c) -> (b, d)
cross (f, g) (x, y) = (f x, g y)

-- Small main
main :: Int
main =
  let givens = [3::Int,4,10]
      target = 70::Int
  in length (solutions givens target)

{-
-- Large main
main =
  let givens = [1,3,7,10,25]
      target = 765
  in length (solutions givens target)
-}
