"""Run the production MIDI/CRC/WAV/error JUnit tests against the compiled app classes."""
from pathlib import Path
import argparse
import os
import subprocess
import sys

sys.stdout.reconfigure(encoding='utf-8', errors='replace')

parser = argparse.ArgumentParser()
parser.add_argument('--kotlin-home', default=os.environ.get('KOTLIN_HOME'))
parser.add_argument('--java', default=None)
parser.add_argument('--verification-root')
args = parser.parse_args()
if not args.kotlin_home:
    raise SystemExit('Kotlin home is not set: pass --kotlin-home or set KOTLIN_HOME')
if not args.java:
    java_home = os.environ.get('JAVA_HOME')
    if not java_home:
        raise SystemExit('Java is not set: pass --java or set JAVA_HOME')
    args.java = str(Path(java_home) / 'bin' / ('java.exe' if os.name == 'nt' else 'java'))
root = Path(__file__).resolve().parents[1]
app = root  # android_app 工程根
out = Path(args.verification_root) if args.verification_root else app / 'build/verification'
app_classes = next(Path(p) for p in (out / 'kotlin-outputs.txt').read_text().splitlines()
                   if 'built_in_kotlinc' in p and p.endswith('classes'))
cache_roots = [Path.home() / '.gradle/caches/modules-2/files-2.1']

def dependency(relative, filename):
    for cache in cache_roots:
        matches = list((cache / relative).glob(f'*/{filename}'))
        if matches:
            return matches[0]
    raise SystemExit(f'Missing test dependency: {filename}')

junit = dependency('junit/junit/4.13.2', 'junit-4.13.2.jar')
hamcrest = dependency('org.hamcrest/hamcrest-core/1.3', 'hamcrest-core-1.3.jar')
libs = [str(p) for p in (out / 'libs').glob('*.jar')]
libs += [p for p in (out / 'artifacts.txt').read_text().splitlines() if p.endswith('.jar')]
libs += [str(app_classes), str(junit), str(hamcrest)]
classpath = ';'.join(libs)
tests = sorted((app / 'app/src/test/java').rglob('*.kt'))
test_classes = out / 'jvm-test-classes'
command = [args.java, '-cp', str(Path(args.kotlin_home) / 'lib/*'), 'org.jetbrains.kotlin.cli.jvm.K2JVMCompiler',
           '-language-version', '2.2', '-api-version', '2.2', '-jvm-target', '11',
           '-no-stdlib', '-no-reflect', '-cp', classpath,
           '-Xfriend-paths=' + str(app_classes), '-d', str(test_classes), *map(str, tests)]
compiled = subprocess.run(command, cwd=app, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
(out / 'jvm-test-compile.log').write_bytes(compiled.stdout)
if compiled.returncode:
    print(compiled.stdout.decode('utf-8', errors='replace'))
    raise SystemExit(compiled.returncode)
test_names = []
for source in tests:
    relative = source.relative_to(app / 'app/src/test/java').with_suffix('')
    test_names.append('.'.join(relative.parts))
result = subprocess.run([args.java, '-cp', str(test_classes) + ';' + classpath,
                         'org.junit.runner.JUnitCore', *test_names],
                        cwd=app, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
(out / 'jvm-test-results.txt').write_bytes(result.stdout)
print(result.stdout.decode('utf-8', errors='replace'))
raise SystemExit(result.returncode)
