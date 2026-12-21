#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p Vendor .build

# Pin the iPhone library code and card assets, independently of any local checkout.
source_version=74de002a83d682f63bafcbccd8b6bd0587f7821a
llama_version=b13171
kiwix_version=14.2.1-2
download() {
    local url="$1" digest="$2" file="$3"
    if [[ ! -s "$file" ]] || ! echo "$digest  $file" | shasum -c -a 256 -s; then
        curl --fail --location --retry 3 --show-error --proto '=https' --proto-redir '=https' "$url" -o "$file"
        echo "$digest  $file" | shasum -c -a 256
    fi
}

if [[ ! -f "Vendor/SuperGem/.stamp-$source_version" ]]; then
    download "https://codeload.github.com/alexup71rus/SuperGem/tar.gz/$source_version" \
        4fd404b009d856dae06c72d40b5c16e00387612f6905ad5373349d78b2f22dc4 .build/supergem-source.tgz
    mkdir -p Vendor/SuperGem
    tar -xf .build/supergem-source.tgz -C Vendor/SuperGem --strip-components=2 \
        "SuperGem-$source_version/SuperGem"
    touch "Vendor/SuperGem/.stamp-$source_version"
fi
mkdir -p Sources/Shared Bridge/Generated Bridge/include
for file in Core/{AdapterImport,ChatReplay} Engines/{CloudDiscovery,OpenAIResponses,RemoteEngine,LocalGemma4} \
            Tools/DocumentSources \
            Skills/{SkillRuntime,SkillTools,SkillDraft,SkillSchema,NativeSkillTools,QuizDeck,WeatherSkillTool,CurrencySkillTool}; do
    cp -p "Vendor/SuperGem/$file.swift" Sources/Shared/
done
cp -p Vendor/SuperGem/Kiwix/ZIMBridge.h Bridge/include/
cp -p Vendor/SuperGem/Kiwix/ZIMBridge.mm Bridge/Generated/

if [[ ! -d Vendor/llama.xcframework/macos-arm64_x86_64/llama.framework ]]; then
    download "https://github.com/ggml-org/llama.cpp/releases/download/$llama_version/llama-$llama_version-xcframework.zip" \
        63ce4af225bd12da9bfde5afe81bcb4e98c9e18a7d8ca6781e8dbc978870a271 .build/llama.zip
    unzip -qo .build/llama.zip 'build-apple/llama.xcframework/*' -d .build
    mv .build/build-apple/llama.xcframework Vendor/
fi
if [[ ! -f Vendor/CoreKiwix.xcframework/macos-arm64_x86_64/merged.a ]]; then
    download "https://download.kiwix.org/release/libkiwix/libkiwix_xcframework-$kiwix_version.tar.gz" \
        14820648788dddc3df8a89ff0820af60d7efc1cfda6c83602989455263ee1561 .build/kiwix.tar.gz
    stage="$(mktemp -d .build/kiwix.XXXXXXXX)"
    tar -xzf .build/kiwix.tar.gz --strip-components=2 -C "$stage"
    mv "$stage/CoreKiwix.xcframework" Vendor/
fi
