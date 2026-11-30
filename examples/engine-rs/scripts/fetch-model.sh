#!/bin/sh
# Downloads the int8 ONNX export of NVIDIA Parakeet TDT 0.6b v3 (CC-BY-4.0,
# see the model card of istupakov/parakeet-tdt-0.6b-v3-onnx) into
# models/parakeet-tdt-0.6b-v3-int8/ next to Cargo.toml, about 670 MB.
set -eu

repo=istupakov/parakeet-tdt-0.6b-v3-onnx
# A fixed revision plus SHA-256 checks, so an upstream re-export cannot
# change the model under a working build.
revision=8f23f0c03c8761650bdb5b40aaf3e40d2c15f1ce

dir="$(cd "$(dirname "$0")/.." && pwd)/models/parakeet-tdt-0.6b-v3-int8"
mkdir -p "$dir"

fetch() {
	name=$1
	sha256=$2
	dest="$dir/$name"
	if [ -f "$dest" ] && echo "$sha256  $dest" | shasum -a 256 -c - >/dev/null 2>&1; then
		echo "$name is already present" >&2
		return
	fi
	echo "downloading $name" >&2
	curl -L --fail --progress-bar -o "$dest.part" \
		"https://huggingface.co/$repo/resolve/$revision/$name"
	if ! echo "$sha256  $dest.part" | shasum -a 256 -c - >/dev/null; then
		rm -f "$dest.part"
		echo "checksum mismatch for $name, expected SHA-256 $sha256" >&2
		exit 1
	fi
	mv "$dest.part" "$dest"
}

fetch encoder-model.int8.onnx 6139d2fa7e1b086097b277c7149725edbab89cc7c7ae64b23c741be4055aff09
fetch decoder_joint-model.int8.onnx eea7483ee3d1a30375daedc8ed83e3960c91b098812127a0d99d1c8977667a70
fetch nemo128.onnx a9fde1486ebfcc08f328d75ad4610c67835fea58c73ba57e3209a6f6cf019e9f
fetch vocab.txt d58544679ea4bc6ac563d1f545eb7d474bd6cfa467f0a6e2c1dc1c7d37e3c35d

echo "model ready in $dir" >&2
