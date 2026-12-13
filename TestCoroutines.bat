@echo off
.\zig-out\bin\scc.exe < .\testing\coroutines.scy > .\testing\coroutines.c
gcc .\testing\coroutines.c -std=c23 -o .\testing\coroutines.exe
.\testing\coroutines.exe