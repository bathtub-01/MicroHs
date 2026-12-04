module Braun where

import Prelude()
import NanoPrelude

data Tree =
    Branch Int Tree Tree
  | Empty

insertTree :: Int -> Tree -> Tree
insertTree x Empty = Branch x Empty Empty
insertTree x (Branch y t0 t1) = Branch x (insertTree y t1) t0

size :: Tree -> Int
size Empty = 0
size (Branch x t0 t1) = size t0 + size t1 + 1

fromList :: [Int] -> Tree
fromList [] = Empty
fromList (x : xs) = insertTree x (fromList xs)

fromList' :: [Int] -> Tree
fromList' [] = Empty
fromList' (x : xs) = Branch x l r
  where (odds, evens) = unravel xs
        l = fromList' odds
        r = fromList' evens
  
unravel :: [a] -> ([a], [a])
unravel [] = ([], [])
unravel (x : xs) = (x : evens, odds)
  where (odds, evens) = unravel xs

toList :: Tree -> [Int]
toList Empty = []
toList (Branch x t0 t1) = x : ilv (toList t0) (toList t1)

ilv :: [a] -> [a] -> [a]
ilv [] ys = ys
ilv (x : xs) [] = x : xs
ilv (x : xs) (y : ys) = x : y : ilv xs ys

equal :: [Int] -> [Int] -> Bool
equal [] [] = True
equal [] (y : ys) = False
equal (x : xs) [] = False
equal (x : xs) (y : ys) =
  case (==) x y of
    False -> False
    True -> equal xs ys

prop :: [Int] -> Bool
prop xs = equal xs (toList (fromList xs))

int :: Bool -> Int
int True = 1::Int
int False = 0::Int

-- Small main
main :: Int
main = int (all prop (replicate 2 (enumFromTo 0 255)))

-- Large main
-- main = int (all prop (replicate 6000 (enumFromTo 0 255)))
