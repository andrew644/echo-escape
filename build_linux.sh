#!/usr/bin/env bash

OUT="out/linux"
mkdir -p $OUT
duxc build src/dux/main.dux -o $OUT/game
cp -R ./assets/ ./$OUT/
echo "Build successful"
