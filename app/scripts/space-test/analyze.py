import sys
NOTCH=(790,1010)  # 14" MacBook Pro at 1800 pt wide
rows=[]; marks=[]
for line in open(sys.argv[1] if len(sys.argv)>1 else 'run.csv'):
    p=line.rstrip('\n').split(',',5)
    if p[1]=='MARK': marks.append((float(p[0]),p[2])); continue
    t,sid,st,bar,py=float(p[0]),int(p[1]),int(p[2]),int(p[3]),int(p[4])
    wins=[w.split(':') for w in p[5].split()] if len(p)>5 and p[5] else []
    # By place, not width: a Left Wing with one icon is as narrow as the gap icon.
    # The shelf's invisible hover window, as wide as the notch (it slides along in
    # swipes), is neither.
    on=[(int(w),int(x)) for w,a,x,*_ in wins if float(a)>0.5 and int(w)!=NOTCH[1]-NOTCH[0]]
    W=any(x+w<=NOTCH[0]+2 for w,x in on)
    G=any(x>=NOTCH[1]-2 for w,x in on)
    rows.append((t,sid,st,bar,py,W,G))
def edges(i):
    out=[]; prev=None
    for r in rows:
        v=r[i]
        if prev is not None and v!=prev: out.append((r[0],v))
        prev=v
    return out
issues=[]
# space changes
prev=None
for r in rows:
    if prev and r[1]!=prev[1]:
        t0=r[0]; kind='full screen' if r[2]==4 else 'desktop'
        if r[2]!=4:
            # time until bar drawn and wing shown
            tb=next((x[0] for x in rows if x[0]>=t0 and x[3]),None)
            tw=next((x[0] for x in rows if x[0]>=t0 and x[5]),None)
            tg=next((x[0] for x in rows if x[0]>=t0 and x[6]),None)
            f=lambda v: 'never' if v is None else '%d ms'%((v-(tb or t0))*1000)
            print(f"{t0:7.2f} -> {kind} {r[1]}: bar after {int(((tb or t0)-t0)*1000)} ms; wing {f(tw)} after bar; gap {f(tg)} after bar")
        else:
            print(f"{t0:7.2f} -> {kind} {r[1]}")
    prev=r
# reveals in full screen: bar rising edge while type 4
for i in range(1,len(rows)):
    a,b=rows[i-1],rows[i]
    if b[2]==4 and b[3] and not a[3] and a[1]==b[1]:
        tw=next((x[0] for x in rows[i:] if x[5] or not x[3]),None)
        ok = tw is not None and rows[[x[0] for x in rows].index(tw)][5]
        tg=next((x[0] for x in rows[i:] if x[6] or not x[3]),None)
        print(f"{b[0]:7.2f}   reveal in {b[1]}: wing {'%d ms'%((tw-b[0])*1000) if ok else 'NOT SHOWN'} after bar; gap {'%d ms'%((tg-b[0])*1000) if tg else '-'}")
# flicker: W goes false then true within 0.6s while bar true throughout
for col,name in ((5,'wing'),(6,'gap')):
    ed=edges(col)
    for (t1,v1),(t2,v2) in zip(ed,ed[1:]):
        if v1==False and v2==True and t2-t1<0.6:
            seg=[r for r in rows if t1<=r[0]<=t2]
            if all(r[3] for r in seg) and len(set(r[1] for r in seg))==1:
                print(f"{t1:7.2f}   FLICKER {name}: off {int((t2-t1)*1000)} ms while bar shown (space {seg[0][1]})")
    # ghost: visible while bar not drawn for >250ms
    run=None
    for r in rows:
        bad = r[col] and not r[3]
        if bad and run is None: run=r[0]
        if not bad and run is not None:
            if r[0]-run>0.012: print(f"{run:7.2f}   GHOST {name}: shown without the bar for {int((r[0]-run)*1000)} ms")
            run=None
# missing: bar shown >0.6s on a Space but wing never shown in that stretch
inswipe=[r for r in rows if r[5] or r[6]]
fs=[r for r in rows if r[2]==4]
bad=[r for r in fs if (r[5] or r[6]) and not r[3]]
print(f"full screen: {len(fs)} samples, Left Wing or gap icon on without the real bar in {len(bad)}")
print("marks:", " | ".join(f"{t:.1f} {m}" for t,m in marks if not m.startswith("event")))
