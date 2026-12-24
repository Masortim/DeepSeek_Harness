# Набирает строки в консоли другого процесса, как с клавиатуры: каждая строка
# завершается Enter. Перенаправленный ввод не годится: powershell -File
# вычитывает его сам, и Read-Host в скрипте ничего не получает.
param([int]$ProcessId, [string]$Text)

$ErrorActionPreference = 'Stop'
Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;

public static class Keys {
    [StructLayout(LayoutKind.Explicit, CharSet = CharSet.Unicode, Size = 20)]
    struct Record {
        [FieldOffset(0)] public ushort Type;
        [FieldOffset(4)] public int Down;
        [FieldOffset(8)] public ushort Repeat;
        [FieldOffset(10)] public ushort Key;
        [FieldOffset(12)] public ushort Scan;
        [FieldOffset(14)] public char Char;
        [FieldOffset(16)] public uint Control;
    }
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool FreeConsole();
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool AttachConsole(int pid);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr CreateFileW(string name, uint access, uint share, IntPtr security, uint mode, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool WriteConsoleInputW(IntPtr console, Record[] records, int count, out int written);

    public static void Send(int pid, string text) {
        FreeConsole();
        if (!AttachConsole(pid)) throw new Win32Exception();
        IntPtr input = CreateFileW("CONIN$", 0xC0000000, 3, IntPtr.Zero, 3, 0, IntPtr.Zero);
        if (input == new IntPtr(-1)) throw new Win32Exception();
        foreach (char c in text) {
            Record down = new Record { Type = 1, Down = 1, Repeat = 1, Key = (ushort)(c == '\r' ? 13 : 0), Char = c };
            Record up = down;
            up.Down = 0;
            int written;
            if (!WriteConsoleInputW(input, new[] { down, up }, 2, out written)) throw new Win32Exception();
        }
    }
}
'@
[Keys]::Send($ProcessId, (($Text -split '\|') -join "`r") + "`r")
