"""Compile all production Kotlin/Compose sources with the Android Studio Kotlin compiler.

Offline fallback used when Gradle dependencies are unavailable; it does not
replace the normal Gradle Kotlin build.
All generated classpath data, classes, extracted jars and logs stay in build/.
"""
from pathlib import Path
import argparse
import os
import subprocess
import sys
import zipfile

sys.stdout.reconfigure(encoding='utf-8', errors='replace')

parser = argparse.ArgumentParser()
parser.add_argument('--kotlin-home', default=os.environ.get('KOTLIN_HOME'))
parser.add_argument('--java', default=None)
parser.add_argument('--sdk', default=os.environ.get('ANDROID_HOME') or os.environ.get('ANDROID_SDK_ROOT'))
parser.add_argument('--verification-root')
parser.add_argument('--project-build-root')
args = parser.parse_args()
if not args.kotlin_home:
    raise SystemExit('Kotlin home is not set: pass --kotlin-home or set KOTLIN_HOME')
if not args.java:
    java_home = os.environ.get('JAVA_HOME')
    if not java_home:
        raise SystemExit('Java is not set: pass --java or set JAVA_HOME')
    args.java = str(Path(java_home) / 'bin' / ('java.exe' if os.name == 'nt' else 'java'))
if not args.sdk:
    raise SystemExit('Android SDK is not set: pass --sdk or set ANDROID_HOME')
root = Path(__file__).resolve().parents[1]  # android_app 工程根
build_root = Path(args.project_build_root) if args.project_build_root else root / 'app/build'
out = Path(args.verification_root) if args.verification_root else root / 'build/verification'
libs = out / 'libs'
libs.mkdir(parents=True, exist_ok=True)
classpath = []
for number, entry in enumerate((out / 'artifacts.txt').read_text().splitlines()):
    artifact = Path(entry)
    if artifact.suffix == '.aar':
        with zipfile.ZipFile(artifact) as archive:
            for item in archive.namelist():
                if item == 'classes.jar' or (item.startswith('libs/') and item.endswith('.jar')):
                    target = libs / f'{number}-{Path(item).name}'
                    target.write_bytes(archive.read(item))
                    classpath.append(str(target))
    elif artifact.suffix == '.jar':
        classpath.append(str(artifact))
android_jar = next((p for name in ('android-37.0', 'android-37')
                    if (p := Path(args.sdk) / 'platforms' / name / 'android.jar').exists()), None)
if android_jar is None:
    raise SystemExit('Android API 37 SDK is missing')
classpath.append(str(android_jar))
classpath.extend(str(f) for f in (build_root / 'intermediates/compile_r_class_jar').rglob('R.jar'))
sources = sorted((root / 'app/src/main/java').rglob('*.kt'))
output = next(Path(p) for p in (out / 'kotlin-outputs.txt').read_text().splitlines()
              if 'built_in_kotlinc' in p and p.endswith('classes'))
command = [args.java, '-cp', str(Path(args.kotlin_home) / 'lib/*'),
           'org.jetbrains.kotlin.cli.jvm.K2JVMCompiler',
           '-language-version', '2.2', '-api-version', '2.2', '-jvm-target', '11',
           '-no-stdlib', '-no-reflect', '-cp', ';'.join(classpath),
           '-Xplugin=' + str(Path(args.kotlin_home) / 'lib/compose-compiler-plugin.jar'),
           '-d', str(output), *map(str, sources)]
result = subprocess.run(command, cwd=root, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
(out / 'source-compile.log').write_bytes(result.stdout)
print('Android source compilation:', 'PASS' if result.returncode == 0 else 'FAIL')
if result.returncode:
    print(result.stdout.decode('utf-8', errors='replace'))
raise SystemExit(result.returncode)
