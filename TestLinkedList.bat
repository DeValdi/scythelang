@echo off
.\zig-out\bin\scc.exe < .\testing\linkedlist.scy > .\testing\linkedlist.c
gcc .\testing\linkedlist.c -std=c23 -o .\testing\linkedlist.exe
.\testing\linkedlist.exe