#!/usr/bin/env python3
"""Command-line doubles for a throwaway OpenWrt root. Never run on a router."""
import hashlib
import json
import os
from pathlib import Path
import re
import sys

r=Path(os.environ["XRAY_TEST_ROOT"]); data=r/"fake"; data.mkdir(exist_ok=True)
name=Path(sys.argv[0]).name
a=sys.argv[1:]
def f(k): return data/k
def get(k,d=""): return f(k).read_text() if f(k).exists() else d
def put(k,v="1"): f(k).write_text(v)
def rm(k): f(k).unlink(missing_ok=True)
def record(t):
    with f("calls").open("a") as out: print(t,file=out)
def done(b): sys.exit(0 if b else 1)
def emit(obj): print(json.dumps(obj))
def cfg(): return r/"etc/xray-geo/config.json"
def nftfile(): return r/"etc/nftables.d/95-xray-geo.nft"
FIXTURE=json.loads((Path(__file__).resolve().parent/"fixtures/netbird-forward.json").read_text())["nftables"]
def meta(k): return {"meta":{"key":k}}
def comparison(left,op,right): return {"match":{"left":left,"op":op,"right":right}}
def ctr(): return {"counter":{"packets":0,"bytes":0}}
def guard_expr(n,line):
    dev=re.search(r'iifname (?:!= )?"([^"]+)"',line)
    verdict={"drop":None} if " counter drop" in line else {"return":None}
    if not dev: return [{"drop":None}]
    if n=="xray_geo_forward_guard":
        return [comparison(meta("iifname"),"==",dev[1]),comparison(meta("nfproto"),"==","ipv4"),comparison({"&":[meta("mark"),1073741824]},"==",1073741824),ctr(),verdict]
    m=re.search(r"ip daddr ([0-9.]+) tcp dport (\d+)",line)
    if not m: return [{"drop":None}]
    return [comparison(meta("iifname"),"!=",dev[1]),comparison({"payload":{"protocol":"ip","field":"daddr"}},"==",m[1]),comparison({"payload":{"protocol":"tcp","field":"dport"}},"==",int(m[2])),ctr(),verdict]
def gate_expr():
    return [comparison(meta("l4proto"),"==",{"set":["tcp","udp"]}),{"tproxy":{"family":"ip","addr":"127.0.0.1","port":12347}},{"mangle":{"key":{"meta":{"key":"mark"}},"value":{"|":[{"meta":{"key":"mark"}},1073741824]}}},ctr(),{"accept":None}]
def table():
    if get("table-override"): return json.loads(get("table-override"))
    rules=get("firewall"); out=[]; handle=100
    preroute=[x["rule"] for x in FIXTURE if x.get("rule",{}).get("chain")=="xray_geo_prerouting"]
    cache=json.loads(get("chain-cache","{}"))
    current=set()
    for n,body in re.findall(r"^chain (\w+) \{\n(.*?)^\}",rules,flags=re.M|re.S):
        current.add(n); core=n.replace("xray_geo_safe_","xray_geo_")
        attr=dict(family="inet",table="fw4",name=n,handle=handle);handle+=1
        hook=re.search(r"type filter hook (\w+) priority (.*?); policy accept;",body)
        if hook: attr.update(type="filter",hook=hook[1],prio=-145 if hook[1]=="prerouting" and "mangle" in hook[2] else -1,policy="accept")
        if 'comment "xray-geo:v2";' in body: attr["comment"]="xray-geo:v2"
        if n in cache:
            # nft flush table retains chain objects, including immutable hook
            # and original userdata. It does NOT add comments to an old object.
            attr=cache[n]
        out.append({"chain":attr})
        seq=0
        for l in body.splitlines():
            if not l.strip() or l.lstrip().startswith(("type ","comment ")): continue
            expr=[{"match":{}}] if " return" in l else [{"drop":None}]
            if core=="xray_geo_prerouting" and seq<len(preroute):
                expr=json.loads(json.dumps(preroute[seq]["expr"]))
                if seq==0:
                    dev=re.search(r'iifname != "([^"]+)"',l)
                    if dev: expr[0]["match"]["right"]=dev[1]
                if seq==6:
                    if "tproxy ip to" in l: expr=gate_expr()
                    elif "xray_geo_safe_tproxy" in l: expr[-1]={"jump":{"target":"xray_geo_safe_tproxy"}}
                if seq==7 and "counter return" in l: expr[-1]={"return":None}
            elif core in ("xray_geo_forward_guard","xray_geo_socks_input"):
                expr=guard_expr(core,l)
            rr=dict(family="inet",table="fw4",chain=n,handle=handle,expr=expr);handle+=1;seq+=1
            if 'comment "xray-geo:v2"' in l: rr["comment"]="xray-geo:v2"
            out.append({"rule":rr})
    for n,attr in cache.items():
        if n not in current:
            out.append({"chain":attr})
            if n=="xray_geo_forward_guard" and attr.get("hook")=="forward" and get("netbird-inject"):
                out.extend(x for x in FIXTURE if x.get("rule",{}).get("handle") in (306,307))
    if get("gate"):
        n="xray_geo_safe_tproxy" if "xray_geo_safe_tproxy" in current else "xray_geo_tproxy"
        if n in current:
            x={"family":"inet","table":"fw4","chain":n,"handle":handle,"expr":gate_expr()}
            if 'comment "xray-geo:v2"' in get("gate"): x["comment"]="xray-geo:v2"
            out.append({"rule":x})
    if get("foreign-fw"): out.append({"rule":{"chain":"xray_geo_safe_tproxy","expr":[{"drop":None}]}})
    return {"nftables":out}
if name=="manager-control":
    state="manager"; op=a[-1]
    if op in ("enabled","running"): done(bool(get(state)) if op=="running" else (r/"etc/rc.d/S95xray-geo").is_symlink())
    if op in ("start","boot"): put(state); record("manager start")
    if op in ("stop","disable"): rm(state); record("manager stop")
elif name=="xray-init":
    op=a[0]
    if op in ("running","enabled"): done(bool(get("xrunning")) if op=="running" else (r/"etc/rc.d/S99xray").is_symlink())
    if op in ("start","restart"):
        if get("badstart"): sys.exit(1)
        put("loaded-config",hashlib.sha256(cfg().read_bytes()).hexdigest()); put("xrunning"); put("tcp"); put("udp"); record("xray "+op)
    elif op=="stop": rm("xrunning"); rm("tcp"); rm("udp"); record("xray stop")
    elif op=="enable":
        x=r/"etc/rc.d/S99xray"
        if not x.is_symlink(): x.symlink_to("../init.d/xray")
elif name=="ubus":
    if a[1]=="network.interface.lan": emit({"l3_device":"lab-lan"})
    elif a[1]=="service":
        ins={}
        if get("xrunning"): ins={"xray":{"running":True,"pid":999999,
                   "command":[str(r/"usr/bin/xray"),"run","-config",str(cfg()),"-format","json"]}}
        emit({"xray":{"instances":ins}})
elif name=="ip":
    cmd=" ".join(a)
    if "addr show" in cmd: print("    inet 192.0.2.1/24 scope global lab-lan")
    elif "rule show" in cmd:
        print(get("rule"),end="")
        if "pref 90" not in cmd: print(get("netbird"),end="")
    elif "route show" in cmd: print(get("route"),end="")
    elif "rule add" in cmd:
        if get("rule"): sys.exit(1)
        dev=a[a.index("iif")+1]; put("rule",f"90: from all fwmark 0x40000000/0x40000000 iif {dev} lookup 190 proto 242\n"); record("route rule add")
    elif "route add" in cmd:
        if get("route"): sys.exit(1)
        put("route","2 default dev lo proto 242 scope 254\n"); record("route entry add")
    elif "route del" in cmd: rm("route"); record("route entry del")
    elif "rule del" in cmd: rm("rule"); record("route rule del")
    else: sys.exit(2)
elif name=="nft":
    cmd=" ".join(a); rules=get("firewall")
    if cmd.startswith("-c -f"): done(not get("invalid-nft"))
    elif cmd.startswith("delete rule inet fw4 xray_geo_tproxy handle "):
        h=int(a[-1]);t=table();prior=t["nftables"]
        rows=[x for x in prior if not (x.get("rule",{}).get("chain")=="xray_geo_tproxy" and x["rule"].get("handle")==h)]
        if len(rows)!=len(prior)-1: sys.exit(1)
        put("table-override",json.dumps({"nftables":rows}));rm("gate");record("legacy gate close")
    elif cmd=="list tables": print("table inet fw4")
    elif cmd=="list chains":
        print("table inet fw4 {"); [print("chain",x["chain"]["name"],"{") for x in table()["nftables"] if "chain" in x]; print("}")
    elif cmd.startswith("-j list table"): emit(table())
    elif "list chain" in cmd:
        n=a[-1]
        if "chain "+n+" {" not in rules: sys.exit(1)
        if "-j" in a: emit({"nftables":[i for i in table()["nftables"] if i.get("rule",{}).get("chain")==n or i.get("chain",{}).get("name")==n]})
        else: print(re.search(r"chain "+re.escape(n)+r" \{\n(.*?)^\}",rules,flags=re.M|re.S)[1].replace("counter drop","counter packets 0 bytes 0 drop"))
    elif cmd.startswith("flush chain"): rm("gate"); record("gate close")
    elif cmd=="-f -":
        script=sys.stdin.read()
        if 'tproxy ip to' not in script: sys.exit(2)
        put("gate",script); record("gate open")
    else: sys.exit(2)
elif name=="fw4":
    # Actual OpenWrt fw4 first flushes table inet fw4, preserving base-chain
    # objects. A later same-name declaration must keep its hook and priority.
    existing={x["chain"]["name"]:x["chain"] for x in table()["nftables"] if "chain" in x}
    candidate=nftfile().read_text() if nftfile().exists() else ""
    clash=False
    for n,hook in re.findall(r"^chain (\w+) \{\n\s*type filter hook (\w+) ",candidate,flags=re.M):
        if n in existing and existing[n].get("hook")!=hook: clash=True
    if a[0]=="check": done(not get("invalid-fw") and not clash)
    elif a[0]=="reload":
        if get("invalid-fw") or clash: sys.exit(1)
        put("chain-cache",json.dumps(existing))
        put("firewall",nftfile().read_text() if nftfile().exists() else ""); rm("gate"); rm("table-override"); record("fw4 reload")
elif name=="apk":
    a=[v for v in a if v not in ["--timeout","15"]]; pkgs=set(get("packages").split())
    if a[:2]==["info","-e"]: done(a[2] in pkgs)
    elif a[:2]==["info","--who-owns"]: print(a[2],"is owned by xray-core-1.0-r1")
    elif a[0] in ("update","add","fix","upgrade"):
        record("apk "+" ".join(a))
        if get("offline"): sys.exit(1)
        if a[0] in ("add","fix"):
            pkgs.update(a[1:]); put("packages"," ".join(sorted(pkgs)))
            if "xray-core" in a:
                (r/"etc/init.d/xray").write_text('#!/bin/sh\nexec xray-init "$@"\n'); (r/"etc/init.d/xray").chmod(0o755)
            for x in ("geoip","geosite"):
                if "v2ray-"+x in a: (r/("usr/share/xray/"+x+".dat")).write_text("data")
elif name=="xray":
    if a[0]=="version": print("Xray 26.11.9 (test double)")
    else:
        conf=json.loads(Path(a[a.index("-config")+1]).read_text()); done(bool(conf["outbounds"]) and not get("badconfig"))
elif name=="sysupgrade":
    assert a==["-l"]
    keep=r/"lib/upgrade/keep.d/xray-geo"
    for line in keep.read_text().splitlines():
        if line.startswith("#"): continue
        p=Path(line)
        if p.is_dir():
            for child in p.rglob("*"):
                if child.is_file() or child.is_symlink(): print(child)
        elif p.exists() or p.is_symlink(): print(p)
elif name=="logger": pass
else: sys.exit(90)
