-- A tiny pure time machine: at each element, show the maximum found
-- strictly before and strictly after that position, in one traversal.
-- It uses forward AND backward Tardis state; there is no IO until the
-- entire description is returned to the UART shell.
module TimeTravel (timeTravel) where

import Prelude()
import NanoPrelude

-- Backward state: the greatest number strictly to our right.
-- Forward state:  the greatest number strictly to our left.
-- 'Nothing' represents the empty side and handles negative numbers.
type Peak = Maybe Int

type Timeline = [(Peak, Int, Peak)]

include :: Int -> Peak -> Peak
include x Nothing = Just x
include x (Just y) = Just (max x y)

timeline :: [Int] -> Tardis Peak Peak Timeline
timeline [] = return []
timeline (x:xs) =
  getPast >>= \past ->
  modifyForwards (include x) >>
  modifyBackwards (include x) >>
  getFuture >>= \future ->
  timeline xs >>= \rest ->
  return ((past, x, future) : rest)

-- 'evalTardis' feeds the seed for the far future (Nothing) backwards,
-- and the seed for the distant past (Nothing) forwards.
-- The right-hand maximum at the FIRST element comes from later actions!
timeTravel :: [Int] -> String
timeTravel [] = "TARDIS: an empty timeline (nothing to see)."
timeTravel xs =
  "TARDIS: past peak <- now -> future peak\r\n" ++
  showTimeline (evalTardis (timeline xs) (Nothing, Nothing))

showTimeline :: Timeline -> String
showTimeline [] = []
showTimeline [entry] = showEntry entry
showTimeline (entry:xs) = showEntry entry ++ "\r\n" ++ showTimeline xs

showEntry :: (Peak, Int, Peak) -> String
showEntry (past, now, future) =
  "  " ++ showPeak past ++ " <- " ++ signedDecimal now ++
  " -> " ++ showPeak future

showPeak :: Peak -> String
showPeak Nothing = "--"
showPeak (Just n) = signedDecimal n

-- Ouros has signed 29-bit integers.  Avoid negating the minimum value
-- (-268435456), which cannot be represented as a positive Ouros Int.
signedDecimal :: Int -> String
signedDecimal n =
  if n >= 0 then decimal n
  else
    let safe = 0 - (n + 1)
        (q, r) = divMod safe 10
    in if r == 9
         then "-" ++ decimal (q + 1) ++ "0"
         else "-" ++ (if q == 0 then [] else decimal q) ++
              [Char (49 + r)]

decimal :: Int -> String
decimal n = go n []
  where
    go x digits =
      let (q, r) = divMod x 10
          next = Char (48 + r) : digits
      in if q == 0 then next else go q next
