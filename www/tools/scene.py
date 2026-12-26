"""画实时 3D 和「窗」用的那张夜景：月亮、云、几层山和雾、水面，前景的草坡、提灯的人、狐狸。原创，不用别人的画面。

  python3 www/tools/scene.py <存到哪个文件夹>      要 numpy 和 Pillow

出三张：win-far（远景）、win-who（人和草坡，带透明）、win-depth（红：看到的远近，绿：人后面的远近）。
换了样子要换文件名（图存一年），reel.js 里跟着改；reel.wgsl 里写着月亮、灯、水面、围巾在画面里的位置，也要对上。"""
import sys
import numpy as np
from PIL import Image, ImageDraw, ImageFilter

OUT = sys.argv[1].rstrip('/') + '/'
W,H=2400,1350; R=np.random.default_rng(7)
Y,X=np.mgrid[0:H,0:W].astype(np.float32); y=Y/H; x=X/W
def lerp(a,b,t): return a+(b-a)*t[...,None]
def col(h): return np.array([int(h[i:i+2],16) for i in (1,3,5)],np.float32)/255
def smooth(a,b,v): t=np.clip((v-a)/(b-a),0,1); return t*t*(3-2*t)
def fbm(cx,cy,seed,oct=6,gain=.5):
    r=np.random.default_rng(seed); out=np.zeros((H,W),np.float32); amp=1; tot=0
    for o in range(oct):
        gx,gy=max(2,int(cx*2**o)),max(2,int(cy*2**o)); g=(r.random((gy+1,gx+1))*255).astype(np.uint8)
        out+=amp*np.asarray(Image.fromarray(g).resize((W,H),Image.BICUBIC),np.float32)/255; tot+=amp; amp*=gain
    return out/tot
def ridge(seed,base,amp,rough,n=9):
    r=np.random.default_rng(seed); v=np.zeros(W); a=1; tot=0; xs=np.linspace(0,1,W)
    for o in range(n):
        k=int(rough*2**o)+2; p=r.random(k+1); q=np.interp(xs*k,np.arange(k+1),p); v+=a*(1-np.abs(2*q-1) if o<2 else q); tot+=a; a*=.46
    return base-amp*(v/tot)
MX,MY,MR=.665,.345,176
# 天
img=np.zeros((H,W,3),np.float32)
stops=[(0,'#03060f'),(.24,'#071428'),(.46,'#12304f'),(.62,'#2f5b7c'),(.8,'#7f9dab')]
for (a,ca),(b,cb) in zip(stops,stops[1:]): m=(y>=a)&(y<=b); t=np.clip((y-a)/(b-a),0,1); img[m]=lerp(col(ca),col(cb),t)[m]
img[y>.8]=col('#8fa9b8')
d=np.hypot(X-MX*W,Y-MY*H)
# 星星
s=np.zeros((H,W),np.float32); n=900; px=R.integers(0,W,n); py=(R.random(n)**1.4*H*.55).astype(int); s[py,px]=R.random(n)**3*1.6+.15; s=np.asarray(Image.fromarray((np.clip(s,0,1.6)/1.6*255).astype(np.uint8)).filter(ImageFilter.GaussianBlur(.9)),np.float32)/255*4.2
img+=(s*smooth(150,520,d)*(1-smooth(.3,.55,y)))[...,None]*np.array([.85,.92,1])
# 月光晕
img+=(np.exp(-(np.maximum(d-MR,0)/70))*.36+np.exp(-(d/430)**1.2)*.34+np.exp(-(d/1000)**1.1)*.12)[...,None]*np.array([.86,.93,1.0])
# 云：月亮附近被照亮
c=fbm(3,5,11); c2=fbm(5,16,12); cl=smooth(.5,.74,c*.55+c2*.45)*np.exp(-((y-.36)/.17)**2); lit=.22+1.15*np.exp(-(d/430)**1.3)
img=img*(1-cl[...,None]*.5)+(cl*lit)[...,None]*np.array([.62,.74,.92])*.62
# 月亮
m=smooth(MR+1.4,MR-1.4,d); u=(X-MX*W)/MR; v0=(Y-MY*H)/MR; mare=np.zeros((H,W),np.float32)
for a,b,r1,k in ((-.34,-.36,.30,.9),(-.08,-.46,.22,.7),(-.46,.02,.26,.8),(-.30,.30,.24,.55),(.22,-.30,.20,.8),(.34,-.04,.24,.75),(.10,-.02,.16,.4),(.52,-.22,.12,.5)): mare+=k*np.exp(-(((u-a)**2+(v0-b)**2)/r1**2)**1.3)
mare=np.clip(mare,0,1)*(.72+.56*fbm(26,15,5,5)); disc=1.0-.20*mare-.05*(fbm(60,34,15,3)-.5); moon=np.clip(disc,0,1)[...,None]*np.array([1.0,.972,.905]); img=img*(1-m[...,None])+moon*m[...,None]
veil=smooth(.50,.74,c2)*np.exp(-((y-MY-.075)/.032)**2)*m; img=img*(1-veil[...,None]*.5)+veil[...,None]*np.array([.52,.62,.76])*.5
# 山
WL=.795   # 水面
layers=[(41,.70,.30,5,'#5d8099',.9),(48,.735,.27,5,'#426680',.84),(23,.765,.21,5,'#274a66',.78),(36,.80,.17,6,'#122c44',.6)]
DZ=np.ones((H,W),np.float32); DZ[d<MR+2]=.93
for (sd,b,a,rg,cc,fg),zz in zip(layers,(.74,.60,.47,.36)):
    r=ridge(sd,b,a,rg)*H; dd=Y-r[None,:]; mk=smooth(-1.1,1.1,dd); DZ=np.where(dd>0,zz,DZ)
    tex=fbm(30,60,sd+50,4)-.5; shade=col(cc)*(1+.16*tex[...,None]); kk=np.exp(-(np.arange(-260,261)/110)**2); sm=np.convolve(np.pad(r,260,mode='edge'),kk/kk.sum(),'valid'); fog=smooth(-.02*H,.17*H,Y-sm[None,:])*fg; fc=col('#a9c0cd')
    body=shade*(1-fog[...,None])+fc*fog[...,None]*(.72+.42*np.exp(-((x-MX)/.24)**2))[...,None]
    img=img*(1-mk[...,None])+body*mk[...,None]
fogb=np.exp(-((y-.765)/.035)**2)*(.35+.65*fbm(4,9,31)); img=img*(1-.55*fogb[...,None])+.55*fogb[...,None]*np.array([.70,.80,.86])
# 水：把上面倒过来，压暗，加横纹；月光拉成一道
top=int(WL*H); hh=H-top; DZ[top:]=np.linspace(.34,.10,hh)[:,None]; src=img[top-1::-1][:hh].copy(); rip=np.random.default_rng(3).normal(0,1,(hh,1))*np.linspace(1,11,hh)[:,None]; wob=(np.sin(np.linspace(0,46,hh))[:,None]*np.linspace(.6,8,hh)[:,None]+rip*.5)
ix=np.clip(np.arange(W)[None,:]+wob,0,W-1).astype(int); src=np.take_along_axis(src,ix[...,None].repeat(3,-1),1); t=np.linspace(0,1,hh)[:,None,None]; water=src*(.62-.3*t)+np.array([.02,.05,.10])*(.4+.6*t)
wy=np.linspace(0,1,hh)[:,None]; g=np.exp(-((x[top:]-MX)/(.016+.05*wy))**2); streak=np.asarray(Image.fromarray((np.random.default_rng(9).random((hh//3,W//22))*255).astype(np.uint8)).resize((W,hh),Image.BICUBIC),np.float32)/255
water+=(g*smooth(.42,.74,streak)*(1.05-.35*wy))[...,None]*np.array([1,.95,.84])*.95; img[top:]=water
# 四角压一点，颗粒防色带
v=1-.42*smooth(.55,1.05,np.hypot((x-.5)*1.02,(y-.5)*.92)*1.42); img*=v[...,None]; img+=R.normal(0,.0042,(H,W,1))
# 光晕铺开一点、对比拉一点
b=np.asarray(Image.fromarray((np.clip(img,0,1)*255).astype(np.uint8)).filter(ImageFilter.GaussianBlur(26)),np.float32)/255; img=1-(1-np.clip(img,0,1))*(1-np.clip(b-.42,0,1)*.42); img=np.clip(img,0,1); img=img*img*(3-2*img)*.35+img*.65
far=Image.fromarray((np.clip(img,0,1)**(1/1.04)*255).astype(np.uint8))

# ── 前景
S=2; PW,PH=W*S,H*S
def blobs(shapes,r):
    """几块拼成一个影子：先糊再切，接缝就圆了"""
    im=Image.new('L',(PW,PH),0); g=ImageDraw.Draw(im)
    for k,a in shapes:
        a=[(px*S,py*S) for px,py in a]
        if k=='poly': g.polygon(a,fill=255)
        elif k=='oval': g.ellipse([*a[0],*a[1]],fill=255)
        else: w=int(k)*S; g.line(a,fill=255,width=w,joint='curve'); [g.ellipse([px-w/2,py-w/2,px+w/2,py+w/2],fill=255) for px,py in (a[0],a[-1])]
    a=np.asarray(im.filter(ImageFilter.GaussianBlur(r*S)),np.float32)/255; return np.clip((a-.5)*r*S*.9+.5,0,1)
def curve(p,n=14):
    p=[p[0],*p,p[-1]]; o=[]
    for i in range(1,len(p)-2):
        for t in np.linspace(0,1,n,endpoint=False):
            a,b,c,e=map(np.array,(p[i-1],p[i],p[i+1],p[i+2])); o.append(tuple(.5*(2*b+(c-a)*t+(2*a-5*b+4*c-e)*t*t+(3*b-a-3*c+e)*t**3)))
    return o+[p[-2]]
def ribbon(p,w0,w1):
    c=np.array(curve(p)); d_=np.gradient(c,axis=0); nrm=np.stack([-d_[:,1],d_[:,0]],1); nrm/=np.linalg.norm(nrm,axis=1,keepdims=True)+1e-6; w=np.linspace(w0,w1,len(c))[:,None]/2; return [tuple(q) for q in np.vstack([c+nrm*w,(c-nrm*w)[::-1]])]
xs=np.arange(W); hill=.905*H-150*np.exp(-((xs/W-.27)/.17)**2)-22*np.exp(-((xs/W-.05)/.09)**2)+92*smooth(.44,.86,(xs/W).astype(np.float32))+3.2*np.sin(xs/31)+2.2*np.sin(xs/13+1)
fx=.285*W; fy=hill[int(fx)]+5
def at(l): return [(fx+a,fy+b) for a,b in l]
who=[('poly',at(curve([(-34,-352),(-52,-322),(-55,-262),(-58,-200),(-84,-116),(-100,-80),(-58,-72),(-18,-80),(20,-72),(56,-78),(50,-140),(44,-208),(46,-268),(56,-318),(36,-352),(0,-362)]))),
     ('oval',at([(-29,-430),(31,-362)])),('poly',at(curve([(-26,-424),(-44,-396),(-62,-366),(-78,-352),(-52,-356),(-60,-340),(-34,-352),(-10,-350),(8,-372),(4,-420)]))),
     ('20',at(curve([(40,-332),(66,-298),(94,-276),(122,-288)]))),('oval',at([(115,-298),(134,-279)])),
     ('17',at([(-24,-84),(-26,-10)])),('17',at([(17,-84),(20,-10)])),('poly',at([(-36,-30),(-17,-30),(-13,-10),(-6,3),(-36,3)])),('poly',at([(10,-30),(29,-30),(33,-11),(45,-5),(45,3),(10,3)]))]
scarf=[('poly',at(ribbon([(4,-352),(-44,-368),(-96,-350),(-146,-368),(-204,-356)],23,3))),('poly',at(ribbon([(0,-346),(-46,-342),(-88,-320),(-138,-330)],18,3))),('poly',at(curve([(-27,-370),(2,-362),(30,-372),(35,-350),(4,-338),(-30,-346),(-27,-370)])))]
gx=fx-206; gy=hill[int(gx)]+6
def ft(l): return [(gx+a,gy+b) for a,b in l]
fox=[('poly',ft(curve([(26,-92),(6,-86),(-16,-66),(-32,-36),(-34,-8),(-20,0),(34,0),(44,-4),(40,-30),(42,-62),(38,-84),(26,-92)]))),('oval',ft([(12,-124),(56,-84)])),('poly',ft([(44,-114),(76,-97),(74,-91),(46,-88)])),('poly',ft([(14,-112),(16,-148),(33,-121)])),('poly',ft([(33,-121),(46,-148),(51,-112)])),('poly',ft(curve([(-22,-20),(-50,-18),(-72,-32),(-82,-58),(-80,-92),(-102,-70),(-110,-38),(-96,-8),(-60,4),(-20,2),(-22,-20)])))]
SC=blobs(scarf,1.4); A=np.maximum.reduce([blobs(who,1.7),blobs(fox,1.7),SC])
# 草
g=Image.new('L',(PW,PH),0); dg=ImageDraw.Draw(g); r=np.random.default_rng(21)
for px in r.uniform(-20,W+20,5200):
    q=int(np.clip(px,0,W-1)); h=r.gamma(3.2,5.2)*(1+.5*(abs(px-fx)>330)); ln=r.normal(-5,6); y0=hill[q]+r.uniform(-2,16); w=r.uniform(1.5,3.2)
    dg.polygon([((px-w)*S,(y0+6)*S),((px+ln*.45-w*.4)*S,(y0-h*.55)*S),((px+ln)*S,(y0-h)*S),((px+ln*.45+w*.6)*S,(y0-h*.55)*S),((px+w)*S,(y0+6)*S)],fill=255)
dg.polygon([(0,PH),*[(int(a)*S,hill[int(a)]*S) for a in xs[::4]],(PW,hill[-1]*S),(PW,PH)],fill=255); G=np.asarray(g,np.float32)/255
def down(a): return np.asarray(Image.fromarray((np.clip(a,0,1)*255).astype(np.uint8)).resize((W,H),Image.LANCZOS),np.float32)/255
def rim(a,dx,dy,b): sh=np.roll(np.roll(a,int(dx*S),1),int(dy*S),0); return down(np.clip(a-sh,0,1)) if b==0 else np.asarray(Image.fromarray((down(np.clip(a-sh,0,1))*255).astype(np.uint8)).filter(ImageFilter.GaussianBlur(b)),np.float32)/255
body,grass=down(A),down(G); al=np.maximum(body,grass)
lx,ly=fx+126,fy-236; dl=np.hypot(X-lx,Y-ly); warm=np.exp(-(dl/120)**1.1); far_w=np.exp(-(dl/330)**1.2)
rgb=np.zeros((H,W,3),np.float32)+col('#050a14'); rgb+=(.05*smooth(.7,1,y))[...,None]*np.array([.3,.5,.7])*0
sc=down(SC); rgb=rgb*(1-sc[...,None])+sc[...,None]*(col('#4d0d12')*(.55+.5*fbm(60,40,77,3)[...,None])); rgb+=(rim(A,-2.5,1.5,0)*.6+rim(A,-7,4,3)*.10)[...,None]*np.array([.74,.86,1.0])*body[...,None]
near=np.exp(-((x-MX)/.4)**2); rgb+=(rim(G,-1,2,0)*(.10+.34*near))[...,None]*np.array([.6,.76,.95])*(1-body[...,None])
rgb+=(rim(A,-4,0,1)*warm*1.15+body*np.exp(-(dl/80)**1.5)*.22)[...,None]*np.array([1.0,.62,.26])
gl=grass*(1-body)*(np.exp(-(np.hypot((X-lx),(Y-fy)*2.1)/250)**1.3)); rgb+=(gl*(.10+.62*rim(G,0,3,1)))[...,None]*np.array([1.0,.66,.28])
# 灯
def box(x0,y0,x1,y1,rr):
    im=Image.new('L',(PW,PH),0); ImageDraw.Draw(im).rounded_rectangle([x0*S,y0*S,x1*S,y1*S],rr*S,fill=255); return down(np.asarray(im,np.float32)/255)
frame=np.maximum.reduce([box(lx-17,ly-29,lx+17,ly-21,3),box(lx-19,ly+22,lx+19,ly+30,3),box(lx-16,ly-24,lx-12.5,ly+26,1),box(lx+12.5,ly-24,lx+16,ly+26,1),box(lx-1.6,ly-52,lx+1.6,ly-28,1)]); glass=box(lx-13,ly-22,lx+13,ly+23,2)
fl=np.exp(-(((X-lx)/7)**2+((Y-ly-2)/13)**2)); lamp=glass[...,None]*(np.array([1.0,.70,.30])*.86+fl[...,None]*np.array([.4,.5,.55])); al=np.maximum(al,np.maximum(frame,glass)); rgb=rgb*(1-glass[...,None])+lamp; rgb=rgb*(1-frame[...,None])+col('#150c06')*frame[...,None]
# 灯的光晕、萤火虫：半透明地加在外面
halo=np.exp(-(dl/64)**1.05)*.66+np.exp(-(dl/210)**1.15)*.20; hc=np.array([1.0,.69,.33])
rf=np.random.default_rng(5); fire=np.zeros((H,W),np.float32)
for a,b,k in zip(rf.normal(fx+60,250,17),rf.uniform(fy-250,fy+10,17),rf.uniform(.35,1,17)): q=np.hypot(X-a,Y-b); fire+=k*(np.exp(-(q/2.6)**2)+.22*np.exp(-(q/13)**1.4))
ga=np.clip(halo,0,1); out=1-(1-al)*(1-ga); pre=(1-(1-np.clip(rgb,0,1)*al[...,None])*(1-ga[...,None]*hc*.92)); c3=np.where(out[...,None]>1e-3,pre/np.maximum(out[...,None],1e-3),hc)
who=Image.fromarray((np.dstack([np.clip(c3,0,1),np.clip(out,0,1)])*255).astype(np.uint8),'RGBA');

ZF=DZ.copy(); gr=np.clip((Y-hill[None,:])/(H*.2),0,1); DZ=np.where(grass>.5,.085-.05*gr,DZ); DZ=np.where(body>.5,.045,DZ); DZ=np.where((body>.5)&(X<gx+90),.055,DZ); DZ=np.where(np.maximum(frame,glass)>.5,.04,DZ)
g8=lambda a:np.asarray(Image.fromarray((np.clip(a,0,1)*255).round().astype(np.uint8)).resize((1024,576),Image.NEAREST)); q=np.dstack([g8(DZ),g8(ZF),np.zeros((576,1024),np.uint8)]); Image.fromarray(q,'RGB').save(OUT+'win-depth-3.png',optimize=True)
# ── 存
far.convert('RGB').resize((2048,1152),Image.LANCZOS).save(OUT+'win-far-2.webp',quality=88,method=6)
# 透明的图先乘上透明度再缩，不然边上发黑
a=np.asarray(who,np.float32)/255; c=[np.asarray(Image.fromarray(a[...,i]*a[...,3] if i<3 else a[...,3]).resize((2048,1152),Image.LANCZOS),np.float32) for i in range(4)]
al=np.clip(c[3],0,1); rgb=[np.clip(np.where(al>.004,x/np.maximum(al,.004),0),0,1) for x in c[:3]]
Image.fromarray((np.dstack([*rgb,al])*255).astype(np.uint8),'RGBA').save(OUT+'win-who-2.webp',quality=88,method=6)
print('画好了', OUT)
