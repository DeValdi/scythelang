@echo off
.\zig-out\bin\scc.exe < .\testing\helloworld.scy > .\testing\helloworld.c
gcc .\testing\helloworld.c -std=c23 -o .\testing\helloworld.exe
.\testing\helloworld.exe