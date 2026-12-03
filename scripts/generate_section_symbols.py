#!/usr/bin/env python3
"""Regenerates the custom sidebar SF Symbols in Sources/HoloApp/Assets.xcassets from 24pt stroke designs. Requires `pip install picosvg`."""
S='fill="none" stroke="#000" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"'
F='fill="#000"'
icons = {
 "holo.desk": f'''<rect x="2.5" y="4.5" width="19" height="15" rx="2.6" {S}/>
<rect x="9" y="10.2" width="6" height="3.6" rx="0.9" {F}/>
<circle cx="6.3" cy="8.3" r="1.15" {F}/><circle cx="17.7" cy="8.3" r="1.15" {F}/>
<circle cx="6.3" cy="15.7" r="1.15" {F}/><circle cx="17.7" cy="15.7" r="1.15" {F}/>''',
 "holo.calibrate": f'''<path d="M3 7.5V5.5a2.5 2.5 0 0 1 2.5-2.5h2 M16.5 3h2a2.5 2.5 0 0 1 2.5 2.5v2 M21 16.5v2a2.5 2.5 0 0 1-2.5 2.5h-2 M7.5 21h-2A2.5 2.5 0 0 1 3 18.5v-2" {S}/>
<circle cx="12" cy="12" r="5" {S}/><circle cx="12" cy="12" r="1.9" {F}/>''',
 "holo.actions": f'''<path d="M14.2 2.8 7.6 12.6h5.2l-1.6 8.6 7.2-10.4h-5.3z" {S}/>
<path d="M5.4 8.4a6 6 0 0 0 0 7.2 M2.6 6.2a9.6 9.6 0 0 0 0 11.6" {S}/>''',
 "holo.evaluate": f'''<rect x="3" y="3" width="7.5" height="7.5" rx="2" {S}/><rect x="13.5" y="3" width="7.5" height="7.5" rx="2" {S}/>
<rect x="3" y="13.5" width="7.5" height="7.5" rx="2" {S}/><path d="M13.6 17.6l2.6 2.7 4.9-5.6" {S}/>''',
 "holo.diagnostics": f'''<path d="M4 13.75v3 M8 8.25v8.5 M12 3.75v13 M16 7.25v9.5 M20 11.75v5 M3 20.25h18" {S}/>''',
}
import re,os,subprocess,json,tempfile
TMP=os.path.join(tempfile.gettempdir(),"holo-symbol.svg")

OUT=os.path.join(os.path.dirname(__file__),"..","Sources","HoloApp","Assets.xcassets")
os.makedirs(OUT,exist_ok=True)
json.dump({"info":{"author":"xcode","version":1}},open(f"{OUT}/Contents.json","w"),indent=2)
# (variant, baseline, capline, scale) — SF Symbols template 3.0 guide positions
variants=[("S",696,625.541,4.3),("M",1126,1055.54,5.4),("L",1556,1485.54,7.0)]
CX=1650
def paths(body,scale,cy):
    tx=CX-12*scale; ty=cy-12*scale
    src=f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 3300 2200" width="3300" height="2200"><g transform="matrix({scale} 0 0 {scale} {tx:.3f} {ty:.3f})">{body}</g></svg>'
    open(TMP,"w").write(src)
    out=subprocess.run(["picosvg",TMP],capture_output=True,text=True,check=True).stdout
    return re.findall(r' d="([^"]*)"',out), tx, tx+24*scale
for name,body in icons.items():
    guides=[];syms=[]
    for v,base,cap,scale in variants:
        cy=(base+cap)/2
        ds,l,r=paths(body,scale,cy)
        guides+= [f'<line id="Baseline-{v}" x1="263" x2="3036" y1="{base}" y2="{base}" style="fill:none;stroke:#27AAE1;stroke-width:0.5"/>',
                  f'<line id="Capline-{v}" x1="263" x2="3036" y1="{cap}" y2="{cap}" style="fill:none;stroke:#27AAE1;stroke-width:0.5"/>']
        syms.append(f'<g id="Regular-{v}">'+"".join(f'<path d="{d}"/>' for d in ds)+'</g>')
        guides+= [f'<line id="left-margin-Regular-{v}" x1="{l:.3f}" x2="{l:.3f}" y1="{cap-100}" y2="{base+30}" style="fill:none;stroke:#00AEEF;stroke-width:0.5"/>',
                  f'<line id="right-margin-Regular-{v}" x1="{r:.3f}" x2="{r:.3f}" y1="{cap-100}" y2="{base+30}" style="fill:none;stroke:#00AEEF;stroke-width:0.5"/>']
    svg=f'''<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE svg PUBLIC "-//W3C//DTD SVG 1.1//EN" "http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd">
<svg version="1.1" xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="3300" height="2200">
<!--glyph: "{name}", point size: 100.0, template writer version: "138.0.0"-->
<g id="Notes"><text style="font-family:'LucidaGrande';font-size:13" x="263" y="292">Holo custom symbol: {name}</text></g>
<g id="Guides">
{chr(10).join(guides)}
</g>
<g id="Symbols">
{chr(10).join(syms)}
</g>
</svg>
'''
    d=f"{OUT}/{name}.symbolset"; os.makedirs(d,exist_ok=True)
    open(f"{d}/{name}.svg","w").write(svg)
    json.dump({"info":{"author":"xcode","version":1},"symbols":[{"filename":f"{name}.svg","idiom":"universal"}]},open(f"{d}/Contents.json","w"),indent=2)
print("ok")
