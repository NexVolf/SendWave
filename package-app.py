#!/usr/bin/env python3
"""Build, package, and optionally install EdgeBar + bundled EdgePortal Android APK."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile

SWIFT_RUNTIME_DIR = Path('/Library/Developer/CommandLineTools/usr/lib/swift-6.2/macosx')
SPAN_DYLIB = SWIFT_RUNTIME_DIR / 'libswiftCompatibilitySpan.dylib'
DEFAULT_JDK17 = Path('/opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home')
DEFAULT_ANDROID_SDK_CANDIDATES = [
    Path('/opt/homebrew/share/android-commandlinetools'),
    Path.home() / 'Library/Android/sdk',
]

ICON_GENERATOR_SWIFT = r'''
import AppKit
import CoreGraphics
import Foundation

let outDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let specs: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

func drawIcon(size: Int) -> Data? {
    let s = CGFloat(size)
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: size,
        pixelsHigh: size,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else { return nil }
    rep.size = NSSize(width: s, height: s)

    NSGraphicsContext.saveGraphicsState()
    guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
    NSGraphicsContext.current = ctx
    let cg = ctx.cgContext

    let inset = s * 0.08
    let card = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let corner = s * 0.21
    let bgPath = CGPath(roundedRect: card, cornerWidth: corner, cornerHeight: corner, transform: nil)

    cg.saveGState()
    cg.addPath(bgPath)
    cg.clip()

    let colors = [
        NSColor(calibratedRed: 0.11, green: 0.12, blue: 0.16, alpha: 1).cgColor,
        NSColor(calibratedRed: 0.05, green: 0.05, blue: 0.07, alpha: 1).cgColor,
    ] as CFArray
    if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
        cg.drawLinearGradient(grad, start: CGPoint(x: s / 2, y: card.maxY), end: CGPoint(x: s / 2, y: card.minY), options: [])
    }

    // Left edge brightness bar (warm amber)
    let barW = card.width * 0.12
    let barH = card.height * 0.56
    let barY = card.midY - barH * 0.50
    let leftTrack = CGRect(x: card.minX + card.width * 0.13, y: barY, width: barW, height: barH)
    cg.setFillColor(NSColor.white.withAlphaComponent(0.14).cgColor)
    cg.addPath(CGPath(roundedRect: leftTrack, cornerWidth: barW / 2, cornerHeight: barW / 2, transform: nil))
    cg.fillPath()

    let leftFill = CGRect(x: leftTrack.minX, y: leftTrack.minY, width: barW, height: barH * 0.72)
    cg.setFillColor(NSColor(calibratedRed: 1.0, green: 0.78, blue: 0.25, alpha: 1).cgColor)
    cg.addPath(CGPath(roundedRect: leftFill, cornerWidth: barW / 2, cornerHeight: barW / 2, transform: nil))
    cg.fillPath()

    // Right edge volume bar (cyan blue)
    let rightTrack = CGRect(x: card.maxX - card.width * 0.13 - barW, y: barY, width: barW, height: barH)
    cg.setFillColor(NSColor.white.withAlphaComponent(0.14).cgColor)
    cg.addPath(CGPath(roundedRect: rightTrack, cornerWidth: barW / 2, cornerHeight: barW / 2, transform: nil))
    cg.fillPath()

    let rightFill = CGRect(x: rightTrack.minX, y: rightTrack.minY, width: barW, height: barH * 0.55)
    cg.setFillColor(NSColor(calibratedRed: 0.35, green: 0.78, blue: 1.0, alpha: 1).cgColor)
    cg.addPath(CGPath(roundedRect: rightFill, cornerWidth: barW / 2, cornerHeight: barW / 2, transform: nil))
    cg.fillPath()

    // Center minimal trackpad indicator frame
    let padW = card.width * 0.28
    let padH = card.height * 0.22
    let padRect = CGRect(x: card.midX - padW / 2, y: card.minY + card.height * 0.22, width: padW, height: padH)
    cg.setStrokeColor(NSColor.white.withAlphaComponent(0.22).cgColor)
    cg.setLineWidth(max(1.0, s * 0.015))
    cg.addPath(CGPath(roundedRect: padRect, cornerWidth: s * 0.04, cornerHeight: s * 0.04, transform: nil))
    cg.strokePath()

    cg.restoreGState()

    // Subtle rim
    cg.setStrokeColor(NSColor.white.withAlphaComponent(0.18).cgColor)
    cg.setLineWidth(max(1.0, s * 0.012))
    cg.addPath(bgPath)
    cg.strokePath()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

for (name, size) in specs {
    if let data = drawIcon(size: size) {
        try data.write(to: outDir.appendingPathComponent(name))
    }
}
'''


def generate_icns(resources_dir: Path) -> bool:
    iconutil = shutil.which('iconutil')
    swift = shutil.which('swift')
    if not iconutil or not swift:
        return False

    with tempfile.TemporaryDirectory() as tmp:
        tmp_path = Path(tmp)
        iconset = tmp_path / 'AppIcon.iconset'
        iconset.mkdir()
        script = tmp_path / 'gen_icon.swift'
        script.write_text(ICON_GENERATOR_SWIFT)
        subprocess.run([swift, str(script), str(iconset)], check=True)
        subprocess.run([iconutil, '-c', 'icns', str(iconset), '-o', str(resources_dir / 'AppIcon.icns')], check=True)
    return True


def resolve_android_env() -> tuple[dict[str, str], Path | None]:
    env = os.environ.copy()
    if DEFAULT_JDK17.exists():
        env['JAVA_HOME'] = str(DEFAULT_JDK17)
        env['PATH'] = f"{DEFAULT_JDK17 / 'bin'}:{env.get('PATH', '')}"

    sdk_root: Path | None = None
    for candidate_str in [env.get('ANDROID_HOME'), env.get('ANDROID_SDK_ROOT')]:
        if candidate_str and Path(candidate_str).exists():
            sdk_root = Path(candidate_str)
            break
    if sdk_root is None:
        for candidate in DEFAULT_ANDROID_SDK_CANDIDATES:
            if candidate.exists():
                sdk_root = candidate
                break

    if sdk_root is not None:
        env['ANDROID_HOME'] = str(sdk_root)
        env['ANDROID_SDK_ROOT'] = str(sdk_root)
    env.setdefault('JAVA_TOOL_OPTIONS', '-Djava.net.preferIPv4Stack=true')
    return env, sdk_root


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open('rb') as handle:
        for chunk in iter(lambda: handle.read(64 * 1024), b''):
            digest.update(chunk)
    return digest.hexdigest()


def apk_version(root: Path, apk_path: Path | None) -> str:
    if apk_path is not None:
        meta = apk_path.parent / 'edgeportal-apk.json'
        if meta.exists():
            try:
                data = json.loads(meta.read_text())
                name = str(data.get('versionName', '')).strip()
                if name:
                    return name
            except (ValueError, OSError):
                pass
    gradle = root / 'android/app/build.gradle.kts'
    if gradle.exists():
        for line in gradle.read_text().splitlines():
            if 'versionName' in line and '=' in line:
                return line.split('=', 1)[1].strip().strip('"').strip("'")
    return '0.5.1'


def stage_apk_for_distribution(root: Path, apk_path: Path | None) -> tuple[str, str, Path | None]:
    version = apk_version(root, apk_path)
    versioned_name = f'EdgePortal-{version}.apk'
    dist = root / 'dist'
    dist.mkdir(exist_ok=True)
    if apk_path is None or not apk_path.exists():
        return version, versioned_name, None
    checksum = sha256_file(apk_path)
    target = dist / versioned_name
    shutil.copy2(apk_path, target)
    (dist / f'{versioned_name}.sha256').write_text(f'{checksum}  {versioned_name}\n')
    print(f'Dist APK: {target}')
    print(f'Dist checksum: {dist / (versioned_name + ".sha256")}')
    return version, versioned_name, target


def build_android_apk(root: Path, release_apk: bool, reuse_apk: bool = False) -> Path | None:
    android_dir = root / 'android'
    gradlew = android_dir / 'gradlew'
    apk_path = (
        android_dir / 'app/build/outputs/apk/release/app-release.apk'
        if release_apk
        else android_dir / 'app/build/outputs/apk/debug/app-debug.apk'
    )
    if reuse_apk and apk_path.exists():
        print(f'Reusing existing APK: {apk_path}')
        return apk_path
    if not gradlew.exists():
        return None

    env, sdk_root = resolve_android_env()
    if sdk_root is None:
        print('Warning: Android SDK not found; skipping APK build.')
        return None

    task = 'assembleRelease' if release_apk else 'assembleDebug'
    gradle_cmd = shutil.which('gradle')
    wrapper_cached = any((Path.home() / '.gradle/wrapper/dists').glob('gradle-8.11.1*/**/*.jar'))
    if wrapper_cached or not gradle_cmd:
        subprocess.run([str(gradlew), task], cwd=android_dir, env=env, check=True)
    else:
        env.setdefault('GRADLE_USER_HOME', str(Path.home() / '.gradle_cli'))
        subprocess.run([gradle_cmd, task, '--no-daemon'], cwd=android_dir, env=env, check=True)
    return apk_path if apk_path.exists() else None


def build_and_package(
    release: bool,
    install_path: Path | None,
    skip_apk: bool,
    debug_apk: bool,
    reuse_apk: bool = False,
) -> Path:
    root = Path(__file__).resolve().parent
    config = 'release' if release else 'debug'
    cmd = ['swift', 'build', '--build-system', 'native']
    if release:
        cmd.extend(['-c', 'release'])
    subprocess.run(cmd, cwd=root, check=True)

    apk_path: Path | None = None
    if not skip_apk:
        apk_path = build_android_apk(root, release_apk=not debug_apk, reuse_apk=reuse_apk)
    version, versioned_apk_name, dist_apk = stage_apk_for_distribution(root, apk_path)

    build = root / '.build' / config
    app = root.parent / 'SendWave.app'
    if app.exists():
        shutil.rmtree(app)

    contents = app / 'Contents'
    macos = contents / 'MacOS'
    frameworks = contents / 'Frameworks'
    resources = contents / 'Resources'
    macos.mkdir(parents=True)
    frameworks.mkdir()
    resources.mkdir()

    binary = macos / 'SendWave'
    built_bin = build / 'SendWave' if (build / 'SendWave').exists() else (build / 'EdgeBar')
    shutil.copy2(built_bin, binary)
    shutil.copytree(
        build / 'OpenMultitouchSupportXCF.framework',
        frameworks / 'OpenMultitouchSupportXCF.framework',
        symlinks=True,
    )
    shutil.copy2(SPAN_DYLIB, frameworks / SPAN_DYLIB.name)

    has_icon = generate_icns(resources)
    bundles = sorted(build.glob('*.bundle'))
    has_sendwave_bundle = any(b.name.startswith('SendWave_') for b in bundles)
    for bundle in bundles:
        if has_sendwave_bundle and bundle.name.startswith('EdgeBar_'):
            continue
        dest = resources / bundle.name
        if dest.exists():
            shutil.rmtree(dest)
        shutil.copytree(bundle, dest, symlinks=True)
        print(f'Bundled Resource Bundle: {bundle.name}')
    spec_file = root / 'Sources/EdgeBarCore/Resources/EdgePortalAnimationSpec.json'
    if spec_file.exists():
        shutil.copy2(spec_file, resources / spec_file.name)
    metal_file = root / 'Sources/EdgeBar/Shaders/PortalShaders.metal'
    if metal_file.exists():
        shutil.copy2(metal_file, resources / metal_file.name)
    if apk_path is not None:
        shutil.copy2(apk_path, resources / versioned_apk_name)
        shutil.copy2(apk_path, resources / 'SendWave.apk')
        print(f'Bundled APK: {resources / versioned_apk_name}')
        apk_meta = apk_path.parent / 'edgeportal-apk.json'
        if apk_meta.exists():
            shutil.copy2(apk_meta, resources / 'edgeportal-apk.json')
            print(f'Bundled APK metadata: {resources / "edgeportal-apk.json"}')
        if dist_apk is not None:
            checksum_file = dist_apk.parent / f'{versioned_apk_name}.sha256'
            if checksum_file.exists():
                shutil.copy2(checksum_file, resources / checksum_file.name)

    win_dir = root / 'windows/SendWave.Win'
    if win_dir.exists():
        win_zip_base = resources / 'SendWave-Windows'
        shutil.make_archive(str(win_zip_base), 'zip', root_dir=win_dir)
        print(f'Bundled Windows project archive: {win_zip_base}.zip')

    info = dict(
        CFBundleName='SendWave',
        CFBundleDisplayName='SendWave',
        CFBundleExecutable='SendWave',
        CFBundleIdentifier='local.sendwave.app',
        CFBundlePackageType='APPL',
        CFBundleShortVersionString='0.5.1',
        CFBundleVersion='9',
        LSMinimumSystemVersion='15.0',
        LSUIElement=True,
        NSHighResolutionCapable=True,
        NSLocalNetworkUsageDescription='SendWave discovers and transfers files with your paired Android phone on your local Wi-Fi network.',
        NSBonjourServices=['_edgeportal._tcp'],
    )
    if has_icon:
        info['CFBundleIconFile'] = 'AppIcon'

    with (contents / 'Info.plist').open('wb') as f:
        plistlib.dump(info, f)

    rpath_cmd = ['install_name_tool', '-add_rpath', '@executable_path/../Frameworks']
    otool = subprocess.run(['otool', '-l', str(binary)], capture_output=True, text=True, check=True)
    if str(SWIFT_RUNTIME_DIR) in otool.stdout:
        rpath_cmd.extend(['-delete_rpath', str(SWIFT_RUNTIME_DIR)])
    rpath_cmd.append(str(binary))
    subprocess.run(rpath_cmd, check=True)

    for item in [frameworks / 'OpenMultitouchSupportXCF.framework', frameworks / SPAN_DYLIB.name, app]:
        subprocess.run(['codesign', '--force', '--sign', '-', str(item)], check=True)
    subprocess.run(['codesign', '--verify', '--deep', '--strict', str(app)], check=True)
    print(f'Packaged: {app}')

    if install_path is not None:
        legacy_edgebar = Path('/Applications/EdgeBar.app')
        if install_path == Path('/Applications/SendWave.app') and legacy_edgebar.exists():
            shutil.rmtree(legacy_edgebar)
        if install_path.exists():
            shutil.rmtree(install_path)
        subprocess.run(['ditto', str(app), str(install_path)], check=True)
        subprocess.run(['codesign', '--verify', '--deep', '--strict', str(install_path)], check=True)
        print(f'Installed: {install_path}')

    return install_path or app


def main() -> None:
    parser = argparse.ArgumentParser(description='Build and package SendWave.app + SendWave.apk')
    parser.add_argument('--release', action='store_true', help='Build Mac app with -c release')
    parser.add_argument('--skip-apk', action='store_true', help='Skip building/bundling Android APK')
    parser.add_argument('--debug-apk', action='store_true', help='Bundle debug APK instead of release APK')
    parser.add_argument('--reuse-apk', action='store_true', help='Reuse already-built APK if present instead of invoking Gradle')
    parser.add_argument(
        '--install',
        nargs='?',
        const='/Applications/SendWave.app',
        default=None,
        help='Install packaged app (defaults to /Applications/SendWave.app)',
    )
    args = parser.parse_args()
    install_path = Path(args.install) if args.install else None
    build_and_package(
        release=args.release,
        install_path=install_path,
        skip_apk=args.skip_apk,
        debug_apk=args.debug_apk,
        reuse_apk=args.reuse_apk,
    )


if __name__ == '__main__':
    main()
