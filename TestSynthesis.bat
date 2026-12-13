@echo off
.\zig-out\bin\scc.exe < .\testing\test-in.scy > .\testing\test-out.c
gcc .\testing\test-out.c -std=c23 -o .\testing\test-out.exe
.\testing\test-out.exe