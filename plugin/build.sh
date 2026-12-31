#!/bin/sh
# Builds BagRoom.asi. Needs clang and lld.
# Usage: ./build.sh <folder with ViceHook.lib from the ViceHook SDK>
set -e
lib="$(cd "$1" && pwd)/ViceHook.lib"
cd "$(dirname "$0")"
clang --target=x86_64-pc-windows-msvc -O2 -Wall -Wextra -ffreestanding -fno-stack-protector -c bagroom.c -o bagroom.obj
lld-link /dll /nodefaultlib /entry:DllMain /subsystem:windows /out:BagRoom.asi /implib:bagroom.lib bagroom.obj "$lib"
