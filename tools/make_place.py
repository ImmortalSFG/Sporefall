"""Build sporefall.rbxlx (open it directly in Roblox Studio, no Rojo needed).
Usage: python tools/make_place.py . sporefall.rbxlx"""
import os, sys
root = sys.argv[1]; out = sys.argv[2]
ref = [0]
def r():
    ref[0] += 1; return "RBX%d" % ref[0]
def cdata(s): return "<![CDATA[" + s.replace("]]>", "]]]]><![CDATA[>") + "]]>"
def script(path):
    fn = os.path.basename(path)
    if fn.endswith(".server.luau"): cls, name = "Script", fn[:-12]
    elif fn.endswith(".client.luau"): cls, name = "LocalScript", fn[:-12]
    else: cls, name = "ModuleScript", fn[:-5]
    src = open(path, encoding="utf-8").read()
    return '<Item class="%s" referent="%s"><Properties><string name="Name">%s</string><ProtectedString name="Source">%s</ProtectedString></Properties></Item>' % (cls, r(), name, cdata(src))
def folder(name, d):
    kids = "".join(script(os.path.join(d, f)) for f in sorted(os.listdir(d)) if f.endswith(".luau"))
    return '<Item class="Folder" referent="%s"><Properties><string name="Name">%s</string></Properties>%s</Item>' % (r(), name, kids)
def svc(cls, inner):
    return '<Item class="%s" referent="%s"><Properties><string name="Name">%s</string></Properties>%s</Item>' % (cls, r(), cls, inner)
xml = '<roblox version="4">' + \
    svc("ReplicatedStorage", folder("Shared", os.path.join(root, "src/shared"))) + \
    svc("ServerScriptService", folder("Server", os.path.join(root, "src/server"))) + \
    svc("StarterPlayer", svc("StarterPlayerScripts", folder("Client", os.path.join(root, "src/client")))) + \
    '</roblox>'
open(out, "w", encoding="utf-8").write(xml)
print("wrote", out, len(xml))
