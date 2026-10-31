To build MicroHs, run this at root:

```bash
cabal install --overwrite-policy=always
```

-------

Compile a Haskell program with:

```bash
# compile Scala output for Chisel HDL project
mhs -i../lib Main -oUart.scala
# compile Rust output for the simulator
mhs -i../lib Main -ouart.rs
```

