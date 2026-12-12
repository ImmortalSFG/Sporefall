"""Build tests/_menu_harness.luau: MenuServer.luau wrapped in a function and run
against mocked Roblox services (tests/menu_server/prelude.luau) by the cases in
tests/menu_server/cases.luau. The luau CLI has no file reading, so the module
source is pasted in.
Usage (from the sporefall folder):
    python tools/make_menu_test.py && luau tests/_menu_harness.luau"""
import os
root = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
read = lambda p: open(os.path.join(root, p), encoding="utf-8").read()
src = read("src/server/MenuServer.luau").replace("--!strict", "")
out = (read("tests/menu_server/prelude.luau")
       + "\nlocal function makeMenu(game, require, task, Instance, Enum, os)\n" + src + "\nend\n"
       + read("tests/menu_server/cases.luau"))
open(os.path.join(root, "tests/_menu_harness.luau"), "w", encoding="utf-8").write(out)
print("wrote tests/_menu_harness.luau")
