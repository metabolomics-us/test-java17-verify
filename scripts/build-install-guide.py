#!/usr/bin/env python3
"""Build docs/install-guide.html — a single-page render of the from-scratch tutorial.

The nine tutorial files in docs/runbooks/tutorial/ are the source of truth; this script
transcribes them into one styled, navigable HTML page (the main installation guide).
Regenerate after editing any tutorial step:

    python3 scripts/build-install-guide.py      # needs the 'markdown' package

Paths are derived from this file's location, so it runs from anywhere in the repo.
"""
import os
import re
import html as ihtml
import markdown

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TUT = os.path.join(REPO, "docs", "runbooks", "tutorial")
OUT = os.path.join(REPO, "docs", "install-guide.html")

# (num, title, where-to-run label, kind)  kind drives the pill style
STEPS = [
    ("00", "Overview",              "read first", "ref"),
    ("01", "Prerequisites",         "workstation", "ws"),
    ("02", "Bootstrap the Head",    "workstation", "ws"),
    ("03", "Converge the Head",     "head", "head"),
    ("04", "Provision Storage",     "head + workstation", "head"),
    ("05", "Provision Compute",     "workstation + head", "ws"),
    ("06", "Validate the Cluster",  "head", "head"),
    ("07", "Lifecycle Operations",  "reference", "ref"),
    ("08", "Repair & Health",       "head / workstation", "head"),
]
FILES = {
    "00": "00-overview.md", "01": "01-prerequisites.md", "02": "02-bootstrap-head.md",
    "03": "03-converge.md", "04": "04-provision-storage.md", "05": "05-provision-compute.md",
    "06": "06-validate.md", "07": "07-lifecycle.md", "08": "08-repair.md",
}


def convert(num):
    with open(os.path.join(TUT, FILES[num])) as fh:
        raw = fh.read()
    out = []
    dropped_h1 = False
    for ln in raw.splitlines():
        if not dropped_h1 and ln.startswith("# "):
            dropped_h1 = True
            continue
        if re.match(r"^\*\*Run from:.*\*\*\s*$", ln):
            continue
        out.append(ln)
    body = "\n".join(out).strip()
    h = markdown.markdown(body, extensions=["tables", "fenced_code"])
    # tutorial cross-links -> in-page anchors
    h = re.sub(r'href="(\d\d)-[^"]*\.md"', r'href="#step-\1"', h)
    # other .md/doc links -> plain text (won't resolve in a standalone page)
    h = re.sub(r'<a href="[^"]*\.md[^"]*">(.*?)</a>', r'<span class="exref">\1</span>', h)
    return h


def chip(node, ip, role):
    return (f'<div class="node {role}"><span class="n-id">{node}</span>'
            f'<span class="n-ip">{ip}</span></div>')


head_chip = chip("12", ".31", "head")
storage_chips = chip("10", ".29", "stor") + chip("11", ".30", "stor")
bulk_chips = chip("eclipse", ".160", "bulk wide")
compute = [("1", ".20"), ("3", ".22"), ("4", ".23"), ("5", ".24"),
           ("6", ".25"), ("7", ".26"), ("8", ".27"), ("9", ".28")]
compute_chips = "".join(chip(n, ip, "comp") for n, ip in compute)

index_items, sections = [], []
for num, title, where, kind in STEPS:
    index_items.append(
        f'<a class="idx-row" href="#step-{num}" data-step="{num}">'
        f'<span class="idx-num">{num}</span>'
        f'<span class="idx-title">{title}</span>'
        f'<span class="idx-where p-{kind}">{ihtml.escape(where)}</span></a>'
    )
    sections.append(
        f'<section class="step" id="step-{num}">'
        f'<header class="step-head">'
        f'<div class="step-no">{num}</div>'
        f'<div class="step-meta"><h2>{ihtml.escape(title)}</h2>'
        f'<span class="where p-{kind}">{ihtml.escape(where)}</span></div>'
        f'</header>'
        f'<div class="prose">{convert(num)}</div>'
        f'</section>'
    )

INDEX = "\n".join(index_items)
SECTIONS = "\n".join(sections)

CSS = """
:root{
  --frame:#DCE0E8; --ground:#EEF1F6; --text:#19202B; --muted:#67717F;
  --accent:#C24A1E; --accent-soft:#C24A1E22;
  --line:rgba(25,32,43,.12); --line-strong:rgba(25,32,43,.22);
  --term-bg:#121922; --term-fg:#CFD8E3; --term-mut:#7E8B9C; --term-line:rgba(207,216,227,.13);
  --mono:ui-monospace,"JetBrains Mono","SF Mono","Cascadia Code",Menlo,Consolas,monospace;
  --sans:system-ui,-apple-system,"Segoe UI",Roboto,Helvetica,Arial,sans-serif;
}
*{box-sizing:border-box}
html{scroll-behavior:smooth}
@media (prefers-reduced-motion:reduce){html{scroll-behavior:auto}}
body{margin:0;background:var(--frame);color:var(--text);font-family:var(--sans);
  font-size:16px;line-height:1.7;-webkit-font-smoothing:antialiased}

/* ---- hero ---- */
.hero{max-width:1180px;margin:0 auto;padding:clamp(2.4rem,6vw,4.6rem) clamp(1.1rem,4vw,2.4rem) 1.6rem}
.eyebrow{font-family:var(--mono);font-size:.72rem;letter-spacing:.26em;text-transform:uppercase;
  color:var(--muted);margin:0 0 1.1rem}
.eyebrow b{color:var(--accent);font-weight:600}
.hero h1{font-family:var(--mono);font-weight:600;letter-spacing:-.02em;line-height:1.04;
  font-size:clamp(2.1rem,5.4vw,3.5rem);margin:0 0 1rem;max-width:16ch}
.hero h1 .o{color:var(--accent)}
.lede{font-size:clamp(1.02rem,1.7vw,1.22rem);max-width:60ch;color:#2c3645;margin:0 0 2.2rem}
.lede .em{color:var(--text);border-bottom:2px solid var(--accent-soft);box-shadow:inset 0 -10px 0 var(--accent-soft)}

/* ---- rack / node grid ---- */
.rack{border:1px solid var(--line-strong);background:var(--ground);border-radius:3px;
  padding:1.15rem 1.25rem 1.3rem;max-width:920px}
.rack-cap{display:flex;justify-content:space-between;align-items:baseline;gap:1rem;
  font-family:var(--mono);font-size:.7rem;letter-spacing:.18em;text-transform:uppercase;
  color:var(--muted);border-bottom:1px dashed var(--line);padding-bottom:.7rem;margin-bottom:1rem}
.tiers{display:flex;flex-wrap:wrap;gap:1.4rem}
.tier{display:flex;flex-direction:column;gap:.5rem}
.tier-label{font-family:var(--mono);font-size:.64rem;letter-spacing:.2em;text-transform:uppercase;color:var(--muted)}
.tier-nodes{display:flex;flex-wrap:wrap;gap:.4rem}
.node{display:flex;flex-direction:column;align-items:center;justify-content:center;
  width:52px;height:52px;border:1px solid var(--line-strong);border-radius:2px;background:#fff;
  opacity:0;transform:translateY(6px);animation:rise .5s cubic-bezier(.2,.7,.2,1) forwards}
.node .n-id{font-family:var(--mono);font-weight:600;font-size:.95rem;line-height:1}
.node .n-ip{font-family:var(--mono);font-size:.6rem;color:var(--muted);margin-top:.18rem}
.node.head{border-color:var(--accent);box-shadow:inset 0 0 0 1px var(--accent)}
.node.head .n-id{color:var(--accent)}
.node.stor{background:#e9edf3}
.node.bulk{background:#f3ede6;border-style:dashed}
.node.wide{width:auto;min-width:64px;padding:0 .6rem}
@keyframes rise{to{opacity:1;transform:none}}
@media (prefers-reduced-motion:reduce){.node{animation:none;opacity:1;transform:none}}
.rack-foot{margin-top:1.1rem;font-family:var(--mono);font-size:.68rem;color:var(--muted);
  display:flex;flex-wrap:wrap;gap:1.1rem}
.rack-foot .k{display:inline-flex;align-items:center;gap:.4rem}
.swatch{width:11px;height:11px;border-radius:2px;border:1px solid var(--line-strong)}
.swatch.head{border-color:var(--accent);box-shadow:inset 0 0 0 1px var(--accent)}
.swatch.stor{background:#e9edf3}.swatch.comp{background:#fff}
.swatch.bulk{background:#f3ede6;border-style:dashed}

/* ---- layout ---- */
.wrap{max-width:1180px;margin:2.4rem auto 0;padding:0 clamp(1.1rem,4vw,2.4rem) 5rem;
  display:grid;grid-template-columns:236px minmax(0,1fr);gap:clamp(1.6rem,4vw,3.4rem);align-items:start}

/* ---- index rail ---- */
.rail{position:sticky;top:0;align-self:start;max-height:100vh;overflow:auto;
  padding:1.4rem 0;border-right:1px solid var(--line)}
.rail-cap{font-family:var(--mono);font-size:.66rem;letter-spacing:.22em;text-transform:uppercase;
  color:var(--muted);padding:0 1rem .9rem;margin-bottom:.3rem;border-bottom:1px dashed var(--line)}
.idx-row{display:grid;grid-template-columns:auto 1fr;gap:.1rem .7rem;align-items:center;
  text-decoration:none;color:var(--text);padding:.6rem 1rem;border-left:2px solid transparent;
  transition:background .18s,border-color .18s}
.idx-num{font-family:var(--mono);font-size:.78rem;color:var(--muted);font-weight:600}
.idx-title{font-size:.9rem;font-weight:500}
.idx-where{grid-column:2;font-family:var(--mono);font-size:.6rem;letter-spacing:.06em;
  text-transform:uppercase;color:var(--muted)}
.idx-row:hover{background:var(--ground)}
.idx-row.active{background:var(--ground);border-left-color:var(--accent)}
.idx-row.active .idx-num{color:var(--accent)}

/* ---- steps ---- */
.col{min-width:0}
.step{background:var(--ground);border:1px solid var(--line);border-radius:4px;
  padding:clamp(1.3rem,3vw,2.3rem);margin-bottom:1.5rem;scroll-margin-top:1.2rem}
.step-head{display:flex;gap:1.1rem;align-items:flex-start;
  border-bottom:1px solid var(--line);padding-bottom:1rem;margin-bottom:1.4rem}
.step-no{font-family:var(--mono);font-weight:600;font-size:clamp(1.7rem,4vw,2.5rem);
  color:var(--accent);line-height:.9;letter-spacing:-.03em}
.step-meta{display:flex;flex-direction:column;gap:.5rem;padding-top:.15rem}
.step-meta h2{font-family:var(--mono);font-weight:600;font-size:clamp(1.25rem,2.6vw,1.7rem);
  margin:0;letter-spacing:-.01em;line-height:1.1}

/* where-to-run pills */
.where{align-self:flex-start;font-family:var(--mono);font-size:.66rem;letter-spacing:.14em;
  text-transform:uppercase;padding:.28rem .6rem;border-radius:2px;border:1px solid var(--line-strong)}
.where.p-ws{background:var(--accent);color:#fff;border-color:var(--accent)}
.where.p-head{background:transparent;color:var(--text);border-color:var(--text)}
.where.p-ref{background:transparent;color:var(--muted);border-style:dashed}
.idx-where.p-ws{color:var(--accent)}

/* ---- prose ---- */
.prose>:first-child{margin-top:0}
.prose h2{font-family:var(--mono);font-weight:600;font-size:1.12rem;margin:2.2rem 0 .8rem;
  letter-spacing:-.01em;padding-top:.4rem;border-top:1px dashed var(--line)}
.prose h3{font-family:var(--mono);font-weight:600;font-size:.98rem;margin:1.7rem 0 .6rem;color:#33404f}
.prose p{margin:.7rem 0}
.prose ul,.prose ol{margin:.7rem 0;padding-left:1.3rem}
.prose li{margin:.34rem 0}
.prose li::marker{color:var(--accent)}
.prose a{color:var(--accent);text-decoration:none;border-bottom:1px solid var(--accent-soft)}
.prose a:hover{border-bottom-color:var(--accent)}
.exref{font-style:normal;color:#33404f;border-bottom:1px dotted var(--line-strong)}
.prose strong{font-weight:650}
.prose hr{border:0;border-top:1px solid var(--line);margin:1.8rem 0}

/* inline code on the sheet */
.prose :not(pre)>code{font-family:var(--mono);font-size:.84em;background:#e3e8ef;
  border:1px solid var(--line);border-radius:3px;padding:.08em .36em;color:#243042}

/* terminal panels — the one machine moment */
.prose pre{background:var(--term-bg);color:var(--term-fg);border-radius:5px;
  padding:1rem 1.1rem;overflow-x:auto;margin:1rem 0;font-size:.83rem;line-height:1.6;
  border:1px solid #000;position:relative}
.prose pre::before{content:"";position:absolute;top:0;left:0;right:0;height:3px;
  background:linear-gradient(90deg,var(--accent),var(--accent) 38%,transparent 38%);
  border-radius:5px 5px 0 0}
.prose pre code{font-family:var(--mono);background:none;border:0;padding:0;color:inherit;white-space:pre}

/* datasheet tables */
.prose table{width:100%;border-collapse:collapse;margin:1.1rem 0;font-size:.86rem;display:block;overflow-x:auto}
.prose th{font-family:var(--mono);font-size:.66rem;letter-spacing:.1em;text-transform:uppercase;
  text-align:left;color:var(--muted);border-bottom:1.5px solid var(--line-strong);padding:.5rem .7rem;white-space:nowrap}
.prose td{border-bottom:1px solid var(--line);padding:.5rem .7rem;vertical-align:top}
.prose tr:last-child td{border-bottom:0}
.prose tbody tr:hover{background:#e7ebf2}

/* footer */
.foot{max-width:1180px;margin:0 auto;padding:2rem clamp(1.1rem,4vw,2.4rem) 4rem;
  font-family:var(--mono);font-size:.72rem;color:var(--muted);border-top:1px solid var(--line)}
.foot b{color:var(--text);font-weight:600}

a:focus-visible,.idx-row:focus-visible{outline:2px solid var(--accent);outline-offset:2px;border-radius:2px}

@media (max-width:820px){
  .wrap{grid-template-columns:1fr;gap:0}
  .rail{position:static;max-height:none;border-right:0;border-bottom:1px solid var(--line);
    margin-bottom:1.4rem;display:flex;flex-wrap:wrap;gap:.2rem;padding:.6rem 0}
  .rail-cap{width:100%;border-bottom:0}
  .idx-row{border-left:0;border-bottom:2px solid transparent}
  .idx-row.active{border-left:0;border-bottom-color:var(--accent)}
  .idx-where{display:none}
}
"""

JS = """
const rows=[...document.querySelectorAll('.idx-row')];
const map=new Map(rows.map(r=>[r.dataset.step,r]));
const io=new IntersectionObserver((es)=>{
  es.forEach(e=>{if(e.isIntersecting){
    rows.forEach(r=>r.classList.remove('active'));
    const id=e.target.id.replace('step-','');
    (map.get(id)||{}).classList&&map.get(id).classList.add('active');
  }});
},{rootMargin:'-15% 0px -75% 0px',threshold:0});
document.querySelectorAll('.step').forEach(s=>io.observe(s));
document.querySelectorAll('.node').forEach((n,i)=>n.style.animationDelay=(i*42)+'ms');
"""

PAGE = """<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Fiehnlab Cluster — Build from Bare Metal</title>
<style>__CSS__</style>
</head>
<body>
<div class="hero">
  <p class="eyebrow">Fiehnlab Slurm Cluster · <b>From-scratch build runbook</b> · nine steps</p>
  <h1>Build a cluster from <span class="o">bare metal</span>.</h1>
  <p class="lede">Twelve machines, one command surface. This is the full from-scratch path —
    from an empty BMC to a validated <span class="em">Slurm&nbsp;+&nbsp;BeeGFS</span> cluster running
    multi-node jobs. Follow it in order; each step says <span class="em">which machine</span> you run it from.</p>
  <div class="rack">
    <div class="rack-cap"><span>Target topology</span><span>192.168.5.0/24 fabric</span></div>
    <div class="tiers">
      <div class="tier"><span class="tier-label">Head · control</span><div class="tier-nodes">__HEAD__</div></div>
      <div class="tier"><span class="tier-label">Storage · BeeGFS buddy pair</span><div class="tier-nodes">__STOR__</div></div>
      <div class="tier"><span class="tier-label">Bulk · unmirrored</span><div class="tier-nodes">__BULK__</div></div>
      <div class="tier"><span class="tier-label">Compute · 8 nodes</span><div class="tier-nodes">__COMP__</div></div>
    </div>
    <div class="rack-foot">
      <span class="k"><span class="swatch head"></span>head (Warewulf · Slurm ctld)</span>
      <span class="k"><span class="swatch stor"></span>storage (meta + storage, buddy-mirrored)</span>
      <span class="k"><span class="swatch bulk"></span>bulk (JBOD + mdadm RAID6, no cross-node redundancy)</span>
      <span class="k"><span class="swatch comp"></span>compute (stateless PXE image)</span>
    </div>
  </div>
</div>
<div class="wrap">
  <nav class="rail"><div class="rail-cap">The build · 00–08</div>__INDEX__</nav>
  <main class="col">__SECTIONS__</main>
</div>
<footer class="foot">
  Generated from <b>docs/runbooks/tutorial/00–08</b> by <b>scripts/build-install-guide.py</b> ·
  companion: the Plan&nbsp;B live-rebuild runbook wraps these steps with verification gates and pause
  points. Power/PXE run from the <b>workstation</b> (VLAN 40 → BMC subnet); converge runs from the <b>head</b>.
</footer>
<script>__JS__</script>
</body>
</html>
"""

doc = (PAGE.replace("__CSS__", CSS).replace("__JS__", JS)
       .replace("__HEAD__", head_chip).replace("__STOR__", storage_chips)
       .replace("__BULK__", bulk_chips).replace("__COMP__", compute_chips)
       .replace("__INDEX__", INDEX).replace("__SECTIONS__", SECTIONS))

with open(OUT, "w") as fh:
    fh.write(doc)
print(f"wrote {OUT} ({len(doc)} bytes)")
