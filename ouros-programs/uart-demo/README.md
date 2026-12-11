To build MicroHs, run this at root:

```bash
cabal install --overwrite-policy=always
```

-------

Compile a Haskell program with:

```bash
# compile Scala output for Chisel HDL project
mhs -i../../lib Main -oUart.scala
# compile Rust output for the simulator
mhs -i../../lib Main -ouart.rs
```


## Time travel (pure Tardis monad)

The `tardis` shell command accepts a bracketed list of signed Ouros integers:

```text
ouros> tardis [3, 1, 4, 2]
TARDIS: past peak <- now -> future peak
  -- <- 3 -> 4
  3 <- 1 -> 4
  3 <- 4 -> 2
  4 <- 2 -> --
```

The two sides show the largest value *strictly before* and *strictly after*
that position; `--` means that side of the timeline is empty. Try
`tardis [-5, -2, -9]`, `tardis []`, and `tardis [-268435456, 0]`.
Whitespace is accepted inside the list; malformed lists and integers outside
the signed 29-bit range are rejected with the shell's usual `don't know!`.

`Ouros.Tardis` has two independently flowing pure states. Its bind ties the
backward output of the later computation to the backward input of the earlier
one using a **lazy recursive `let`**. This works only because evaluation is
non-strict. `TimeTravel.timeline` walks the list once, forwarding the past
maximum and sending the future maximum backwards. The UART `IO` operations
happen *outside* the Tardis computation; don't introduce UART output inside
the timeline traversal.

To use this patched demo, place `NanoPrelude.hs` and `Ouros/` under the
MicroHs fork's `lib/` directory, then compile `ouros-uart-demo/Main.hs`
as before:

```bash
cd ouros-uart-demo
mhs -i../lib Main -ouart.rs    # Ouros simulator
mhs -i../lib Main -oUart.scala # Chisel FPGA implementation
```
