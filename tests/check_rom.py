#!/usr/bin/env python3
"""Compiler-only smoke tests. Run after rebuilding mhs with the patch."""
import argparse
import pathlib
import re
import shutil
import subprocess
import tempfile

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--mhs', default='mhs', help='path to rebuilt compiler')
parser.add_argument('--lib', required=True, type=pathlib.Path, help='complete patched MicroHs lib directory')
args = parser.parse_args()
exe = shutil.which(args.mhs)
if exe is None:
    raise SystemExit('Cannot locate mhs: ' + args.mhs)
exe = str(pathlib.Path(exe).resolve())
lib = args.lib.resolve()
tests = pathlib.Path(__file__).resolve().parent
float_ops = ['FAdd', 'FSub', 'FMul', 'FDiv', 'FEQ', 'FNE', 'FLT', 'FLE', 'FGT', 'FGE', 'FNeg', 'IToF']
float_names = ['f+', 'f-', 'f*', 'f/', 'f==', 'f/=', 'f<', 'f<=', 'f>', 'f>=', 'fneg', 'itof']

with tempfile.TemporaryDirectory(prefix='ouros-float-') as tmp:
    def compile_rom(module, ext, ok=True):
        filename = module + '.' + ext
        cmd = [exe, '-i', '-i' + str(lib), '-i' + str(tests), '-o', filename, str(tests / (module + '.hs'))]
        run = subprocess.run(cmd, cwd=tmp, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        if ok and run.returncode != 0:
            raise AssertionError(f'{module}.{ext}: compilation failed\n{run.stdout}')
        if not ok:
            if run.returncode == 0:
                raise AssertionError(f'{module}.{ext}: expected a type error')
            # Report the diagnostic for manual inspection; nonzero alone does not prove a type error.
            print(f'{module}: rejected\n{run.stdout}')
            return ''
        return (pathlib.Path(tmp) / filename).read_text()

    mixed = compile_rom('FloatMixed', 'rs')
    for op in float_ops:
        assert f'Prm({op},false)' in mixed, 'missing Rust opcode ' + op
    for op in ['Add', 'Sub', 'Mul', 'Div', 'EQ', 'LE', 'LT']:
        assert re.search(r'Prm\(' + op + r',\s*(true|false)\)', mixed), 'missing integer opcode ' + op
    assert re.search(r'\bFloat\(1\.5\)', mixed), 'missing float literal'

    scala = compile_rom('FloatMixed', 'scala')
    for op in float_names:
        assert f'prmBuilder("{op}")' in scala, 'missing Scala opcode ' + op
    assert 'floatBuilder(1.5)' in scala

    ints = compile_rom('IntOnly', 'rs')
    assert 'Prm(Add,false)' in ints and 'Int(10)' in ints
    assert not re.search(r'\bFloat\(', ints)
    assert not any(f'Prm({op},' in ints for op in float_ops)
    literals = compile_rom('FloatLiteral', 'rs')
    assert 'Float(1.5)' in literals and 'Float(2.25)' in literals
    assert 'Prm(FAdd,false)' in literals
    compile_rom('BadMixedTypes', 'rs', ok=False)
    compile_rom('BadDecimalInt', 'rs', ok=False)
print('Compiler ROM smoke checks passed. Runtime execution was not tested.')
