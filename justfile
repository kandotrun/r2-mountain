set shell := ["/bin/zsh", "-euo", "pipefail", "-c"]
export PATH := "/opt/homebrew/bin:" + env("PATH")

default:
    @just --list

generate:
    xcodegen generate --spec project.yml

test:
    swift test --package-path Packages/MountainCore

lint:
    swift format lint --strict --recursive App Shared FileProvider Packages/MountainCore/Sources Packages/MountainCore/Tests Packages/MountainCore/Package.swift

format:
    swift format format --in-place --recursive App Shared FileProvider Packages/MountainCore/Sources Packages/MountainCore/Tests Packages/MountainCore/Package.swift

build: generate
    xcodebuild -project R2Mountain.xcodeproj -scheme R2Mountain -configuration Debug -derivedDataPath build/unsigned CODE_SIGNING_ALLOWED=NO build

build-signed: generate
    xcodebuild -project R2Mountain.xcodeproj -scheme R2Mountain -configuration Debug -derivedDataPath build/signed -allowProvisioningUpdates -allowProvisioningDeviceRegistration build

dmg: generate
    xcodebuild -project R2Mountain.xcodeproj -scheme R2Mountain -configuration Release -destination 'generic/platform=macOS' -derivedDataPath build/release CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=NO 'ARCHS=arm64 x86_64' build
    bash scripts/package-dmg.sh "build/release/Build/Products/Release/R2 Mountain.app" build/R2-Mountain-macos-universal-unsigned.dmg

run: build-signed
    open "build/signed/Build/Products/Debug/R2 Mountain.app"

# Writes disposable synthetic objects only; credentials are read from a private file.
test-r2:
    test "${S3_MOUNTAIN_R2_TEST:-0}" = 1
    python3 scripts/r2_contract_probe.py --account-id "$S3_MOUNTAIN_R2_ACCOUNT_ID" --bucket "$S3_MOUNTAIN_R2_BUCKET" --credentials-file "$S3_MOUNTAIN_R2_CREDENTIALS_FILE" --jurisdiction "${S3_MOUNTAIN_R2_JURISDICTION:-standard}" --allow-test-writes
