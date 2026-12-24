/*! (c) 2026 Cuven. All rights reserved. */
const O={wgsl:`struct Frame{
view:vec4f,
flux:vec4f,
pose:vec4f,
probe:vec4f,
gate:vec4f,
pulse:array<vec4f,4>,
ring:vec4f,
word:vec4u,
}
@group(0)@binding(0)var<uniform>u:Frame;
const PI=3.14159265;
const CAM=3.6;
const SLOTS=377u;
const MARK=480.;
const SPACE=600.;
fn h4(n:u32)->vec4f{
var v=vec4u(n,n*747796405u+1u,n^(n>>7u)^2654435769u,(n+13u)*2891336453u)*1664525u+1013904223u;
v.x+=v.y*v.w;v.y+=v.z*v.x;v.z+=v.x*v.y;v.w+=v.y*v.z;
v=v^(v>>vec4u(16u));
v.x+=v.y*v.w;v.y+=v.z*v.x;v.z+=v.x*v.y;v.w+=v.y*v.z;
return vec4f(v>>vec4u(8u))/16777216.;
}
fn turn(v:vec2f,a:f32)->vec2f{let c=cos(a);let s=sin(a);return vec2f(c*v.x - s*v.y,s*v.x+c*v.y);}
fn ease(x:f32)->f32{let t=clamp(x,0.,1.);return t*t*t*(t*(t*6. - 15.)+10.);}
fn silk(p:vec3f,t:f32,k:f32)->vec3f{
var q=p*(1.+.052*sin(dot(p,vec3f(-3.6,2.8,4.3))+t*.93)+.046*sin(dot(p,vec3f(4.9,3.1,-2.2))- t*1.31));
q+=k*.098*sin(q.zxy*vec3f(6.3,7.4,6.9)+q.yzx*vec3f(3.9,2.6,3.3)+t*vec3f(.84,1.02,-.71)+vec3f(5.1,2.7,.8));
q+=k*.058*sin(q.yzx*vec3f(12.2,10.6,11.3)+q.zxy*4.9+t*vec3f(-1.33,1.17,1.52)+vec3f(.4,3.9,1.6));
q+=k*.026*sin(q.zxy*20.+q.yzx*9.+t*vec3f(1.7,-1.9,1.6));
return q;
}
fn strand(s:u32,r:vec4f,b:vec2f,t:f32,va:f32)->vec4f{
let f=f32(s);
let m=h4(s*97u+4409u);
let o=normalize(vec3f(cos(f*1.71+.3)*1.1,1.75*(f+.5)/12. - .875,sin(f*1.71+.3)*1.1)+.16*sin(t*vec3f(.37,.29,.41)+m.xyz*6.28));
let e=normalize(cross(o,vec3f(.21,.93,.30)));
let g=m.w*6.28+.34*sin(t*.43+f);
let a=e*cos(g)+cross(o,e)*sin(g);
let w=r.y*2. - 1.;
let arc=(.60+.24*m.x+.07*sin(t*.8+f*1.3))*w;
let bend=.24*(w*w - .27)*sign(m.y - .4)+.080*sin(w*3.1+t*1.05+f*2.2)+.022*sin(w*7.6 - t*.9+f);
var glow=.5+.5*sin(t*.88+f*2.39+w*.6);
glow=.22+.78*glow*glow;
let wide=(.006+.017*r.x)*(.80+.60*w*w)+(1. - va*glow)*.033;
let rad=.915+.068*sin(f*2.9+t*.62)+.052*sin(w*4.2+f);
return vec4f((rad+b.y*wide*.85)*(o*cos(arc)+a*sin(arc))+cross(o,a)*(bend+b.x*wide),(1. - smoothstep(.50,1.,abs(w)))*glow);
}
struct B{d:vec3f,v:vec3f,heat:f32}
fn burst(p:vec3f,b:vec4f,r:vec4f,q:vec4f)->B{
var o:B;
if(b.z<=0.||b.z>6.){return o;}
let d=p - vec3f(b.xy,.30);
let L=length(d);
let dir=normalize(d+(q.xyz - .5)*(.30+.75*L));
let far=(.42+.95*r.x+3.1*r.w*r.w*r.w)*1.25/(.50+L);
let t=max(b.z - L*.10,0.);
let s0=vec2f(t,max(t - .022,0.));
let go=1. - exp(-s0*3.3);
let wait=.62+.70*q.w;
let k=go*vec2f(1. - ease((s0.x - wait)/1.75),1. - ease((s0.y - wait)/1.75));
let sw=vec3f(sin(p.y*4.3+t*1.7+q.x*6.),sin(p.z*4.7 - t*1.3+q.y*6.),sin(p.x*4.1+t*1.1+q.z*6.))*.20;
o.d=(dir*far+sw*(1.+far*.4))*k.x;
o.v=dir*far*(k.x - k.y);
let a=(1. - ease((t - wait)/1.75))*go.x*.55*(r.y - .15);
o.d=vec3f(turn(o.d.xy,a),o.d.z);
o.heat=exp(-t*2.1)*exp(-L*.85)*step(.0001,t);
return o;
}
fn slotAt(i:u32)->vec2f{let a=f32(i)*2.39996323+u.gate.z;return vec2f(cos(a),sin(a))*sqrt((f32(i)+.6)/f32(SLOTS))*1.12;}
fn carrier(i:u32)->f32{
let bit=(u.word[(i>>5u)&3u]>>(i&31u))&1u;
let hz=select(MARK,SPACE,bit==1u)+f32(3u+(i*5u)% 4u)*.0625;
return cos(2.*PI*fract(hz*u.gate.y+f32(i)*.618034));
}
struct D{@builtin(position)p:vec4f,@location(0)k:vec2f,@location(1)c:vec3f,@location(2)l:f32}
@vertex fn vs(@builtin(vertex_index)vi:u32,@builtin(instance_index)n:u32)->D{
let T=u.view.z;
let t=u.flux.x;
let va=u.flux.y;
let r=h4(n);
let q=h4(n+7340033u);
let bell=(q.x+q.y+q.z+q.w - 2.)*1.73;
let pick=(n*61u)% 100u;
var p:vec3f;
var ink:vec3f;
var al:f32;
var size=1.85+1.70*r.x*r.x+.50*r.x;
var dust=0.;
if(pick<72u){
let halo=pick>55u;
let y=r.y*2. - 1.;
let a=2.*PI*fract(q.x+r.z*7.);
let rad=select(select(.95*pow(r.w,.34),.936+.098*bell,r.z<.82),1.06+.56*pow(r.w,1.8),halo);
p=silk(vec3f(cos(a)*sqrt(1. - y*y),y,sin(a)*sqrt(1. - y*y))*rad,t,select(1.,.5,halo)*(.64+va*.42));
ink=select(mix(vec3f(.050,.300,.640),vec3f(.110,.640,.960),q.y),mix(vec3f(.06,.22,.46),vec3f(.12,.40,.66),q.y),halo);
al=select(.60+.38*q.z,(.30+.40*q.z)*(1. - smoothstep(1.13,1.68,rad)),halo);
size*=select(1.,.82,halo);
}else if(pick<93u){
let w=strand((n/100u)% 12u,r,vec2f(bell*select(1.,2.7,r.z<.22),(fract(r.z*61.)+fract(q.w*97.)+fract(q.x*53.)+r.w - 2.)*1.73),t,va);
p=silk(w.xyz,t,.58*(.64+va*.42));
ink=mix(vec3f(.060,.560,.900),vec3f(.300,.800,1.),q.y);
al=(.16+1.42*w.w)*(.22+.78*va);
size*=.86;
}else{
dust=1.;
p=vec3f((r.x - .5)*3.4*max(u.flux.w,.8)/u.flux.z,(r.y - .5)*3.4/u.flux.z,r.z*3.4 - 2.0);
p+=.16*sin(T*vec3f(.11,.09,.13)+r.wxy*40.);
ink=mix(vec3f(.05,.22,.48),vec3f(.16,.52,.86),q.y);
al=.20+.55*q.z*q.z*(.5+.5*sin(T*(.4+q.x)+q.y*30.));
size=1.3+1.6*r.w;
}
if(dust<.5){
let sh=.5+.5*sin(dot(p,vec3f(5.7,-4.6,4.9))+t*.7+1.4*sin(dot(p,vec3f(-3.1,6.2,3.8))- t*.5));
let ax=vec3f(.2425,.9571,-.1588);
let la=dot(p,ax);
let an=t*.60+.19*la+(.09+.13*la*la)*sin(t*1.1+2.3*la);
let c=cos(an);
p=(p*c+cross(ax,p)*sin(an)+ax*la*(1. - c))*(1.+.018*sin(t*1.7)+.010*sin(t*2.9));
p=vec3f(turn(p.xy,.08*sin(t*.55)),p.z);
al*=(.44+.84*sh)*(.88+.30*p.z);
}
let yz=turn(vec2f(p.y,p.z),u.pose.y);
let xz=turn(vec2f(p.x,yz.y),-u.pose.x);
p=vec3f(xz.x,yz.x,xz.y);
let come=1. - ease(u.gate.x*1.9 - .9*(.35*r.w+.65*q.x));
p+=(normalize(p+(q.xyz - .5))*(1.3+3.2*r.y)+.5*sin(p.zxy*3.+T*.5+r.xyz*6.))*come*(1. - dust);
var lit=0.;
let fs=u.probe.z;
if(fs>.002&&dust<.5){
let R=u.probe.w;
if((n&3u)!=0u){
let pr=CAM/(CAM - p.z);
let d=p.xy*pr - u.probe.xy;
let l=length(d);
let push=fs*R*.92*exp(-(l*l)/(R*R)*1.15);
p+=vec3f(d/max(l,.001)*push/pr,-push*.25);
let ri=(l+push - R*.98)/(R*.16);
al*=1.+.55*fs*exp(-ri*ri);
}else{
let i=(n>>2u)% SLOTS;
let s=slotAt(i);
let near=fs*smoothstep(R*1.20,R*.84,length(s - u.probe.xy));
if(near>.36){
let on=smoothstep(.36,.92,near);
let h=h4(i+(u.word.w&65535u));
let z=.30 - .30*dot(s,s);
let row=(s.y - 1.35+fract(T*.21)*2.9)/.085;
lit=on*on*(select(.15,.66,h.x<.46)+(.10+.16*h.y)*carrier(i)+.75*exp(-row*row)*(.35+h.y));
p=vec3f(s*(CAM - z)/CAM+sin(u.pose.xy)*vec2f(1.,-1.)*z*.30+normalize(r.zw - .5)*sqrt(r.x)*mix(.030,.0046,sqrt(on)),z);
size=1.75+2.3*min(lit,1.);
al=0.;
}else{al*=smoothstep(.36,.04,near);}
}
}
let b1=burst(p,u.pulse[0],r,q);
let b2=burst(p,u.pulse[1],r.yzwx,q.wxyz);
let b3=burst(p,u.pulse[2],r.zwxy,q.zwxy);
let b4=burst(p,u.pulse[3],r.wxyz,q.yzwx);
p+=(b1.d+b2.d+b3.d+b4.d)*(1. - dust*.55);
let v=b1.v+b2.v+b3.v+b4.v;
let heat=b1.heat+b2.heat+b3.heat+b4.heat;
let L=CAM - p.z;
let pr=CAM/max(L,.1);
let half=u.view.y*.5*u.flux.z;
let sc=p.xy*pr*u.flux.z+u.pose.zw;
let base=size*half*.00165*pr*u.gate.w;
let co=abs(L - CAM+.55)*abs(L - CAM+.55)*half*.0011*pr*(1. - min(lit*4.,1.))+come*half*.004;
let hw=clamp(base+co,.75,u.view.y*.030);
let vs2=(v.xy+p.xy*v.z/max(L,.1))*pr*half;
let len=min(length(vs2)*.85,u.view.y*.085);
let ax2=select(vec2f(1.,0.),vs2/max(length(vs2),.0001),len>.2);
let k=vec2f(f32(vi&1u),f32(vi>>1u))*2. - 1.;
let at=ax2*k.x*(hw+len)+vec2f(-ax2.y,ax2.x)*k.y*hw;
var c=ink*al*.70;
c=mix(c,vec3f(.62,.90,1.)*lit,step(.0001,lit)*min(lit*4.,1.));
c+=vec3f(.55,.86,1.)*heat*(.35+.9*r.y);
c*=1.+.8*step(.985,q.z)*(.5+.5*sin(T*3.+r.x*60.));
c*=(base*base)/(hw*(hw+len*.75))*smoothstep(.12,.75,L)*(1. - .35*come);
c*=1.+u.view.w*smoothstep(.25,.9,heat+lit);
let lum=max(c.x,max(c.y,c.z));
var o:D;
o.p=vec4f(select((sc+at/(u.view.y*.5))*vec2f(u.view.y/u.view.x,1.),vec2f(9.),L<.12||lum<.0025),0.,1.);
o.k=vec2f(k.x*(hw+len)/hw,k.y);
o.c=c;
o.l=len/hw;
return o;
}
@fragment fn fs(d:D)->@location(0)vec4f{
let q=vec2f(max(abs(d.k.x)- d.l,0.),d.k.y);
return vec4f(d.c*smoothstep(1.,.16,length(q)),0.);
}
struct F{@builtin(position)p:vec4f,@location(0)q:vec2f}
@vertex fn vb(@builtin(vertex_index)i:u32)->F{
let p=vec2f(f32((i<<1u)&2u),f32(i&2u))*2. - 1.;
var o:F;
o.p=vec4f(p,0.,1.);
o.q=vec2f(p.x*u.view.x/u.view.y,p.y);
return o;
}
fn wave(w:vec2f,b:vec4f)->f32{
if(b.z<=0.||b.z>1.4){return 0.;}
let d=length(w - b.xy);
let r=3.1*(1. - exp(-b.z*1.9));
let e=(d - r)/(.030+r*.05);
return exp(-e*e)*.34*exp(-b.z*3.4)+exp(-d*d*7.)*exp(-b.z*7.)*.55;
}
fn gone(b:vec4f)->f32{return select(0.,(1. - exp(-b.z*5.))*(1. - ease((b.z - 1.)/1.9)),b.z>0.);}
@fragment fn fb(f:F)->@location(0)vec4f{
let w=(f.q - u.pose.zw)/u.flux.z;
let l=length(w);
let on=ease(u.gate.x*1.4 - .3);
let loose=clamp(max(max(gone(u.pulse[0]),gone(u.pulse[1])),max(gone(u.pulse[2]),gone(u.pulse[3]))),0.,1.);
var c=(vec3f(.010,.040,.105)*exp(-l*l*1.1)+vec3f(.002,.008,.026)*exp(-l*.9))*on*(1. - .72*loose);
c+=vec3f(.45,.82,1.)*(wave(w,u.pulse[0])+wave(w,u.pulse[1])+wave(w,u.pulse[2])+wave(w,u.pulse[3]))*(1.+u.view.w*.6);
let e=(length(w - u.ring.xy)- u.ring.z)/.012;
c+=vec3f(.70,.92,1.)*exp(-e*e)*u.ring.w;
let s=1. - exp(-dot(w - u.probe.xy,w - u.probe.xy)/(u.probe.w*u.probe.w)*1.4);
c*=mix(1.,s,u.probe.z*.75);
let j=fract(52.9829189*fract(dot(floor(f.p.xy),vec2f(.06711056,.00583715))));
return vec4f(max(c,vec3f(0.))+(j - .5)/255.,1.);
}`,gl:{vs:`#version 300 es
precision highp float;
precision highp int;
uniform uint naga_vs_first_instance;
struct Frame{
vec4 view;
vec4 flux;
vec4 pose;
vec4 probe;
vec4 gate;
vec4 pulse[4];
vec4 ring;
uvec4 word;
};
struct B{
vec3 d;
vec3 v;
float heat;
};
struct D{
vec4 p;
vec2 k;
vec3 c;
float l;
};
struct F{
vec4 p;
vec2 q;
};
const uint SLOTS=377u;
layout(std140)uniform Frame_block_0Vertex{Frame _group_0_binding_0_vs;};
smooth out vec2 _vs2fs_location0;
smooth out vec3 _vs2fs_location1;
smooth out float _vs2fs_location2;
vec4 h4_(uint n_1){
uvec4 v=uvec4(0u);
v=((uvec4(n_1,((n_1*747796405u)+1u),((n_1^(n_1>>7u))^2654435769u),((n_1+13u)*2891336453u))*1664525u)+uvec4(1013904223u));
uint _e22=v.x;
uint _e24=v.y;
uint _e26=v.w;
v.x=(_e22+(_e24*_e26));
uint _e30=v.y;
uint _e32=v.z;
uint _e34=v.x;
v.y=(_e30+(_e32*_e34));
uint _e38=v.z;
uint _e40=v.x;
uint _e42=v.y;
v.z=(_e38+(_e40*_e42));
uint _e46=v.w;
uint _e48=v.y;
uint _e50=v.z;
v.w=(_e46+(_e48*_e50));
uvec4 _e53=v;
uvec4 _e54=v;
v=(_e53^(_e54>>uvec4(16u)));
uint _e60=v.x;
uint _e62=v.y;
uint _e64=v.w;
v.x=(_e60+(_e62*_e64));
uint _e68=v.y;
uint _e70=v.z;
uint _e72=v.x;
v.y=(_e68+(_e70*_e72));
uint _e76=v.z;
uint _e78=v.x;
uint _e80=v.y;
v.z=(_e76+(_e78*_e80));
uint _e84=v.w;
uint _e86=v.y;
uint _e88=v.z;
v.w=(_e84+(_e86*_e88));
uvec4 _e91=v;
return(vec4((_e91>>uvec4(8u)))/vec4(16777216.0));
}
vec2 turn(vec2 v_1,float a){
float c_2=cos(a);
float s_1=sin(a);
return vec2(((c_2*v_1.x)-(s_1*v_1.y)),((s_1*v_1.x)+(c_2*v_1.y)));
}
float ease(float x){
float t_2=clamp(x,0.0,1.0);
return(((t_2*t_2)*t_2)*((t_2*((t_2*6.0)- 15.0))+10.0));
}
vec3 silk(vec3 p_1,float t,float k){
vec3 q=vec3(0.0);
q=(p_1*((1.0+(0.052*sin((dot(p_1,vec3(-3.6,2.8,4.3))+(t*0.93)))))+(0.046*sin((dot(p_1,vec3(4.9,3.1,-2.2))-(t*1.31))))));
vec3 _e30=q;
vec3 _e33=q;
vec3 _e40=q;
q=(_e30+((k*0.098)*sin(((((_e33.zxy*vec3(6.3,7.4,6.9))+(_e40.yzx*vec3(3.9,2.6,3.3)))+(t*vec3(0.84,1.02,-0.71)))+vec3(5.1,2.7,0.8)))));
vec3 _e62=q;
vec3 _e65=q;
vec3 _e72=q;
q=(_e62+((k*0.058)*sin(((((_e65.yzx*vec3(12.2,10.6,11.3))+(_e72.zxy*4.9))+(t*vec3(-1.33,1.17,1.52)))+vec3(0.4,3.9,1.6)))));
vec3 _e91=q;
vec3 _e94=q;
vec3 _e98=q;
q=(_e91+((k*0.026)*sin((((_e94.zxy*20.0)+(_e98.yzx*9.0))+(t*vec3(1.7,-1.9,1.6))))));
vec3 _e112=q;
return _e112;
}
vec4 strand(uint s,vec4 r,vec2 b,float t_1,float va){
float glow=0.0;
float f_1=float(s);
vec4 _e10=h4_(((s*97u)+4409u));
vec3 o_3=normalize((vec3((cos(((f_1*1.71)+0.3))*1.1),(((1.75*(f_1+0.5))/12.0)- 0.875),(sin(((f_1*1.71)+0.3))*1.1))+(0.16*sin(((t_1*vec3(0.37,0.29,0.41))+(_e10.xyz*6.28))))));
vec3 e=normalize(cross(o_3,vec3(0.21,0.93,0.3)));
float g=((_e10.w*6.28)+(0.34*sin(((t_1*0.43)+f_1))));
vec3 a_1=((e*cos(g))+(cross(o_3,e)*sin(g)));
float w_1=((r.y*2.0)- 1.0);
float arc=(((0.6+(0.24*_e10.x))+(0.07*sin(((t_1*0.8)+(f_1*1.3)))))*w_1);
float bend=((((0.24*((w_1*w_1)- 0.27))*sign((_e10.y - 0.4)))+(0.08*sin((((w_1*3.1)+(t_1*1.05))+(f_1*2.2)))))+(0.022*sin((((w_1*7.6)-(t_1*0.9))+f_1))));
glow=(0.5+(0.5*sin((((t_1*0.88)+(f_1*2.39))+(w_1*0.6)))));
float _e136=glow;
float _e139=glow;
glow=(0.22+((0.78*_e136)*_e139));
float _e154=glow;
float wide=(((0.006+(0.017*r.x))*(0.8+((0.6*w_1)*w_1)))+((1.0 -(va*_e154))*0.033));
float rad=((0.915+(0.068*sin(((f_1*2.9)+(t_1*0.62)))))+(0.052*sin(((w_1*4.2)+f_1))));
float _e201=glow;
return vec4((((rad+((b.y*wide)*0.85))*((o_3*cos(arc))+(a_1*sin(arc))))+(cross(o_3,a_1)*(bend+(b.x*wide)))),((1.0 - smoothstep(0.5,1.0,abs(w_1)))*_e201));
}
B burst(vec3 p_2,vec4 b_1,vec4 r_1,vec4 q_1){
B o_2=B(vec3(0.0),vec3(0.0),0.0);
bool local_2=false;
if(!((b_1.z<=0.0))){
local_2=(b_1.z>6.0);
}else{
local_2=true;
}
bool _e15=local_2;
if(_e15){
B _e16=o_2;
return _e16;
}
vec3 d_1=(p_2 - vec3(b_1.xy,0.3));
float L=length(d_1);
vec3 dir=normalize((d_1+((q_1.xyz - vec3(0.5))*(0.3+(0.75*L)))));
float far=((((0.42+(0.95*r_1.x))+(((3.1*r_1.w)*r_1.w)*r_1.w))*1.25)/(0.5+L));
float t_3=max((b_1.z -(L*0.1)),0.0);
vec2 s0_=vec2(t_3,max((t_3 - 0.022),0.0));
vec2 go=(vec2(1.0)- exp((-(s0_)*3.3)));
float wait=(0.62+(0.7*q_1.w));
float _e78=ease(((s0_.x - wait)/1.75));
float _e85=ease(((s0_.y - wait)/1.75));
vec2 k_1=(go*vec2((1.0 - _e78),(1.0 - _e85)));
vec3 sw=(vec3(sin((((p_2.y*4.3)+(t_3*1.7))+(q_1.x*6.0))),sin((((p_2.z*4.7)-(t_3*1.3))+(q_1.y*6.0))),sin((((p_2.x*4.1)+(t_3*1.1))+(q_1.z*6.0))))*0.2);
o_2.d=(((dir*far)+(sw*(1.0+(far*0.4))))*k_1.x);
o_2.v=((dir*far)*(k_1.x - k_1.y));
float _e145=ease(((t_3 - wait)/1.75));
float a_2=((((1.0 - _e145)*go.x)*0.55)*(r_1.y - 0.15));
vec3 _e158=o_2.d;
vec2 _e160=turn(_e158.xy,a_2);
float _e163=o_2.d.z;
o_2.d=vec3(_e160,_e163);
o_2.heat=((exp((-(t_3)*2.1))*exp((-(L)*0.85)))*step(0.0001,t_3));
B _e178=o_2;
return _e178;
}
vec2 slotAt(uint i_1){
float _e7=_group_0_binding_0_vs.gate.z;
float a_3=((float(i_1)*2.3999631)+_e7);
return((vec2(cos(a_3),sin(a_3))*sqrt(((float(i_1)+0.6)/377.0)))*1.12);
}
float carrier(uint i_2){
uint _e8=_group_0_binding_0_vs.word[((i_2>>5u)&3u)];
uint bit=((_e8>>(i_2&31u))&1u);
uint _e21=(i_2*5u);
float hz=(((bit==1u)? 600.0:480.0)+(float((3u+(_e21 - 4u*(_e21/4u))))*0.0625));
float _e32=_group_0_binding_0_vs.gate.y;
return cos((6.2831855*fract(((hz*_e32)+(float(i_2)*0.618034)))));
}
float wave(vec2 w,vec4 b_2){
bool local_3=false;
if(!((b_2.z<=0.0))){
local_3=(b_2.z>1.4);
}else{
local_3=true;
}
bool _e12=local_3;
if(_e12){
return 0.0;
}
float d_2=length((w - b_2.xy));
float r_2=(3.1*(1.0 - exp((-(b_2.z)*1.9))));
float e_1=((d_2 - r_2)/(0.03+(r_2*0.05)));
return(((exp((-(e_1)*e_1))*0.34)*exp((-(b_2.z)*3.4)))+((exp(((-(d_2)*d_2)*7.0))*exp((-(b_2.z)*7.0)))*0.55));
}
float gone(vec4 b_3){
float _e13=ease(((b_3.z - 1.0)/1.9));
return((b_3.z>0.0)?((1.0 - exp((-(b_3.z)*5.0)))*(1.0 - _e13)):0.0);
}
void main(){
uint vi=uint(gl_VertexID);
uint n=(uint(gl_InstanceID)+naga_vs_first_instance);
vec3 p=vec3(0.0);
vec3 ink=vec3(0.0);
float al=0.0;
float size=0.0;
float dust=0.0;
float lit=0.0;
bool local=false;
vec3 c=vec3(0.0);
D o=D(vec4(0.0),vec2(0.0),vec3(0.0),0.0);
bool local_1=false;
float T=_group_0_binding_0_vs.view.z;
float t_4=_group_0_binding_0_vs.flux.x;
float va_1=_group_0_binding_0_vs.flux.y;
vec4 _e14=h4_(n);
vec4 _e17=h4_((n+7340033u));
float bell=(((((_e17.x+_e17.y)+_e17.z)+_e17.w)- 2.0)*1.73);
uint _e30=(n*61u);
uint pick=(_e30 - 100u*(_e30/100u));
size=((1.85+((1.7*_e14.x)*_e14.x))+(0.5*_e14.x));
if((pick<72u)){
bool halo=(pick>55u);
float y=((_e14.y*2.0)- 1.0);
float a_4=(6.2831855*fract((_e17.x+(_e14.z*7.0))));
float rad_1=(halo ?(1.06+(0.56*pow(_e14.w,1.8))):((_e14.z<0.82)?(0.936+(0.098*bell)):(0.95*pow(_e14.w,0.34))));
vec3 _e110=silk((vec3((cos(a_4)*sqrt((1.0 -(y*y)))),y,(sin(a_4)*sqrt((1.0 -(y*y)))))*rad_1),t_4,((halo ? 0.5:1.0)*(0.64+(va_1*0.42))));
p=_e110;
ink=(halo ? mix(vec3(0.06,0.22,0.46),vec3(0.12,0.4,0.66),_e17.y):mix(vec3(0.05,0.3,0.64),vec3(0.11,0.64,0.96),_e17.y));
al=(halo ?((0.3+(0.4*_e17.z))*(1.0 - smoothstep(1.13,1.68,rad_1))):(0.6+(0.38*_e17.z)));
float _e149=size;
size=(_e149*(halo ? 0.82:1.0));
}else{
if((pick<93u)){
uint _e157=(n/100u);
vec4 _e188=strand((_e157 - 12u*(_e157/12u)),_e14,vec2((bell*((_e14.z<0.22)? 2.7:1.0)),(((((fract((_e14.z*61.0))+fract((_e17.w*97.0)))+fract((_e17.x*53.0)))+_e14.w)- 2.0)*1.73)),t_4,va_1);
vec3 _e196=silk(_e188.xyz,t_4,(0.58*(0.64+(va_1*0.42))));
p=_e196;
ink=mix(vec3(0.06,0.56,0.9),vec3(0.3,0.8,1.0),_e17.y);
al=((0.16+(1.42*_e188.w))*(0.22+(0.78*va_1)));
float _e217=size;
size=(_e217*0.86);
}else{
dust=1.0;
float _e229=_group_0_binding_0_vs.flux.w;
float _e236=_group_0_binding_0_vs.flux.z;
float _e246=_group_0_binding_0_vs.flux.z;
p=vec3(((((_e14.x - 0.5)*3.4)*max(_e229,0.8))/_e236),(((_e14.y - 0.5)*3.4)/_e246),((_e14.z*3.4)- 2.0));
vec3 _e254=p;
p=(_e254+(0.16*sin(((T*vec3(0.11,0.09,0.13))+(_e14.wxy*40.0)))));
ink=mix(vec3(0.05,0.22,0.48),vec3(0.16,0.52,0.86),_e17.y);
al=(0.2+(((0.55*_e17.z)*_e17.z)*(0.5+(0.5*sin(((T*(0.4+_e17.x))+(_e17.y*30.0)))))));
size=(1.3+(1.6*_e14.w));
}
}
float _e304=dust;
if((_e304<0.5)){
vec3 _e307=p;
vec3 _e316=p;
float sh=(0.5+(0.5*sin(((dot(_e307,vec3(5.7,-4.6,4.9))+(t_4*0.7))+(1.4*sin((dot(_e316,vec3(-3.1,6.2,3.8))-(t_4*0.5))))))));
vec3 ax=vec3(0.2425,0.9571,-0.1588);
vec3 _e338=p;
float la=dot(_e338,ax);
float an=(((t_4*0.6)+(0.19*la))+((0.09+((0.13*la)*la))*sin(((t_4*1.1)+(2.3*la)))));
float c_3=cos(an);
vec3 _e359=p;
vec3 _e361=p;
p=((((_e359*c_3)+(cross(ax,_e361)*sin(an)))+((ax*la)*(1.0 - c_3)))*((1.0+(0.018*sin((t_4*1.7))))+(0.01*sin((t_4*2.9)))));
vec3 _e385=p;
vec2 _e392=turn(_e385.xy,(0.08*sin((t_4*0.55))));
float _e394=p.z;
p=vec3(_e392,_e394);
float _e396=al;
float _e402=p.z;
al=(_e396*((0.44+(0.84*sh))*(0.88+(0.3*_e402))));
}
float _e410=p.y;
float _e412=p.z;
float _e417=_group_0_binding_0_vs.pose.y;
vec2 _e418=turn(vec2(_e410,_e412),_e417);
float _e420=p.x;
float _e426=_group_0_binding_0_vs.pose.x;
vec2 _e428=turn(vec2(_e420,_e418.y),-(_e426));
p=vec3(_e428.x,_e418.x,_e428.y);
float _e436=_group_0_binding_0_vs.gate.x;
float _e449=ease(((_e436*1.9)-(0.9*((0.35*_e14.w)+(0.65*_e17.x)))));
float come=(1.0 - _e449);
vec3 _e452=p;
vec3 _e453=p;
vec3 _e466=p;
float _e483=dust;
p=(_e452+((((normalize((_e453+(_e17.xyz - vec3(0.5))))*(1.3+(3.2*_e14.y)))+(0.5*sin((((_e466.zxy*3.0)+vec3((T*0.5)))+(_e14.xyz*6.0)))))*come)*(1.0 - _e483)));
float fs_1=_group_0_binding_0_vs.probe.z;
if((fs_1>0.002)){
float _e498=dust;
local=(_e498<0.5);
}else{
local=false;
}
bool _e502=local;
if(_e502){
float R=_group_0_binding_0_vs.probe.w;
if(((n&3u)!=0u)){
float _e512=p.z;
float pr=(3.6/(3.6 - _e512));
vec3 _e517=p;
vec4 _e522=_group_0_binding_0_vs.probe;
vec2 d_3=((_e517.xy*pr)- _e522.xy);
float l=length(d_3);
float push=(((fs_1*R)*0.92)*exp(((-((l*l))/(R*R))*1.15)));
vec3 _e537=p;
p=(_e537+vec3((((d_3/vec2(max(l,0.001)))*push)/vec2(pr)),(-(push)*0.25)));
float ri=(((l+push)-(R*0.98))/(R*0.16));
float _e557=al;
al=(_e557*(1.0+((0.55*fs_1)*exp((-(ri)*ri)))));
}else{
uint _e568=(n>>2u);
uint i_3=(_e568 - SLOTS*(_e568/SLOTS));
vec2 _e571=slotAt(i_3);
vec4 _e578=_group_0_binding_0_vs.probe;
float near=(fs_1*smoothstep((R*1.2),(R*0.84),length((_e571 - _e578.xy))));
if((near>0.36)){
float on=smoothstep(0.36,0.92,near);
uint _e592=_group_0_binding_0_vs.word.w;
vec4 _e596=h4_((i_3+(_e592&65535u)));
float z=(0.3 -(0.3*dot(_e571,_e571)));
float row=(((_e571.y - 1.35)+(fract((T*0.21))*2.9))/0.085);
float _e625=carrier(i_3);
lit=((on*on)*((((_e596.x<0.46)? 0.66:0.15)+((0.1+(0.16*_e596.y))*_e625))+((0.75*exp((-(row)*row)))*(0.35+_e596.y))));
vec4 _e647=_group_0_binding_0_vs.pose;
p=vec3(((((_e571*(3.6 - z))/vec2(3.6))+(((sin(_e647.xy)*vec2(1.0,-1.0))*z)*0.3))+((normalize((_e14.zw - vec2(0.5)))*sqrt(_e14.x))*mix(0.03,0.0046,sqrt(on)))),z);
float _e673=lit;
size=(1.75+(2.3*min(_e673,1.0)));
al=0.0;
}else{
float _e681=al;
al=(_e681*smoothstep(0.36,0.04,near));
}
}
}
vec3 _e686=p;
vec4 _e690=_group_0_binding_0_vs.pulse[0];
B _e691=burst(_e686,_e690,_e14,_e17);
vec3 _e692=p;
vec4 _e696=_group_0_binding_0_vs.pulse[1];
B _e699=burst(_e692,_e696,_e14.yzwx,_e17.wxyz);
vec3 _e700=p;
vec4 _e704=_group_0_binding_0_vs.pulse[2];
B _e707=burst(_e700,_e704,_e14.zwxy,_e17.zwxy);
vec3 _e708=p;
vec4 _e712=_group_0_binding_0_vs.pulse[3];
B _e715=burst(_e708,_e712,_e14.wxyz,_e17.yzwx);
vec3 _e716=p;
float _e724=dust;
p=(_e716+((((_e691.d+_e699.d)+_e707.d)+_e715.d)*(1.0 -(_e724*0.55))));
vec3 v_2=(((_e691.v+_e699.v)+_e707.v)+_e715.v);
float heat=(((_e691.heat+_e699.heat)+_e707.heat)+_e715.heat);
float _e746=p.z;
float L_1=(3.6 - _e746);
float pr_1=(3.6/max(L_1,0.1));
float _e756=_group_0_binding_0_vs.view.y;
float _e762=_group_0_binding_0_vs.flux.z;
float half_=((_e756*0.5)*_e762);
vec3 _e764=p;
float _e770=_group_0_binding_0_vs.flux.z;
vec4 _e774=_group_0_binding_0_vs.pose;
vec2 sc=(((_e764.xy*pr_1)*_e770)+_e774.zw);
float _e777=size;
float _e785=_group_0_binding_0_vs.gate.w;
float base=((((_e777*half_)*0.00165)*pr_1)*_e785);
float _e802=lit;
float co=((((((abs(((L_1 - 3.6)+0.55))*abs(((L_1 - 3.6)+0.55)))*half_)*0.0011)*pr_1)*(1.0 - min((_e802*4.0),1.0)))+((come*half_)*0.004));
float _e818=_group_0_binding_0_vs.view.y;
float hw=clamp((base+co),0.75,(_e818*0.03));
vec3 _e824=p;
vec2 vs2_=(((v_2.xy+((_e824.xy*v_2.z)/vec2(max(L_1,0.1))))*pr_1)*half_);
float _e841=_group_0_binding_0_vs.view.y;
float len=min((length(vs2_)*0.85),(_e841*0.085));
vec2 ax2_=((len>0.2)?(vs2_/vec2(max(length(vs2_),0.0001))):vec2(1.0,0.0));
vec2 k_2=((vec2(float((vi&1u)),float((vi>>1u)))*2.0)- vec2(1.0));
vec2 at=(((ax2_*k_2.x)*(hw+len))+((vec2(-(ax2_.y),ax2_.x)*k_2.y)*hw));
vec3 _e880=ink;
float _e881=al;
c=((_e880*_e881)*0.7);
vec3 _e886=c;
float _e891=lit;
float _e893=lit;
float _e896=lit;
c=mix(_e886,(vec3(0.62,0.9,1.0)*_e891),(step(0.0001,_e893)*min((_e896*4.0),1.0)));
vec3 _e903=c;
c=(_e903+((vec3(0.55,0.86,1.0)*heat)*(0.35+(0.9*_e14.y))));
vec3 _e916=c;
c=(_e916*(1.0+((0.8*step(0.985,_e17.z))*(0.5+(0.5*sin(((T*3.0)+(_e14.x*60.0))))))));
vec3 _e937=c;
c=(_e937*((((base*base)/(hw*(hw+(len*0.75))))*smoothstep(0.12,0.75,L_1))*(1.0 -(0.35*come))));
vec3 _e954=c;
float _e958=_group_0_binding_0_vs.view.w;
float _e959=lit;
c=(_e954*(1.0+(_e958*smoothstep(0.25,0.9,(heat+_e959)))));
float _e969=c.x;
float _e971=c.y;
float _e973=c.z;
float lum=max(_e969,max(_e971,_e973));
float _e981=_group_0_binding_0_vs.view.y;
float _e990=_group_0_binding_0_vs.view.y;
float _e994=_group_0_binding_0_vs.view.x;
if(!((L_1<0.12))){
local_1=(lum<0.0025);
}else{
local_1=true;
}
bool _e1009=local_1;
o.p=vec4((_e1009 ? vec2(9.0):((sc+(at/vec2((_e981*0.5))))*vec2((_e990/_e994),1.0))),0.0,1.0);
o.k=vec2(((k_2.x*(hw+len))/hw),k_2.y);
vec3 _e1022=c;
o.c=_e1022;
o.l=(len/hw);
D _e1025=o;
gl_Position=_e1025.p;
_vs2fs_location0=_e1025.k;
_vs2fs_location1=_e1025.c;
_vs2fs_location2=_e1025.l;
return;
}`,fs:`#version 300 es
precision highp float;
precision highp int;
struct Frame{
vec4 view;
vec4 flux;
vec4 pose;
vec4 probe;
vec4 gate;
vec4 pulse[4];
vec4 ring;
uvec4 word;
};
struct B{
vec3 d;
vec3 v;
float heat;
};
struct D{
vec4 p;
vec2 k;
vec3 c;
float l;
};
struct F{
vec4 p;
vec2 q;
};
const uint SLOTS=377u;
smooth in vec2 _vs2fs_location0;
smooth in vec3 _vs2fs_location1;
smooth in float _vs2fs_location2;
layout(location=0)out vec4 _fs2p_location0;
vec4 h4_(uint n_1){
uvec4 v=uvec4(0u);
v=((uvec4(n_1,((n_1*747796405u)+1u),((n_1^(n_1>>7u))^2654435769u),((n_1+13u)*2891336453u))*1664525u)+uvec4(1013904223u));
uint _e22=v.x;
uint _e24=v.y;
uint _e26=v.w;
v.x=(_e22+(_e24*_e26));
uint _e30=v.y;
uint _e32=v.z;
uint _e34=v.x;
v.y=(_e30+(_e32*_e34));
uint _e38=v.z;
uint _e40=v.x;
uint _e42=v.y;
v.z=(_e38+(_e40*_e42));
uint _e46=v.w;
uint _e48=v.y;
uint _e50=v.z;
v.w=(_e46+(_e48*_e50));
uvec4 _e53=v;
uvec4 _e54=v;
v=(_e53^(_e54>>uvec4(16u)));
uint _e60=v.x;
uint _e62=v.y;
uint _e64=v.w;
v.x=(_e60+(_e62*_e64));
uint _e68=v.y;
uint _e70=v.z;
uint _e72=v.x;
v.y=(_e68+(_e70*_e72));
uint _e76=v.z;
uint _e78=v.x;
uint _e80=v.y;
v.z=(_e76+(_e78*_e80));
uint _e84=v.w;
uint _e86=v.y;
uint _e88=v.z;
v.w=(_e84+(_e86*_e88));
uvec4 _e91=v;
return(vec4((_e91>>uvec4(8u)))/vec4(16777216.0));
}
vec2 turn(vec2 v_1,float a){
float c_2=cos(a);
float s_1=sin(a);
return vec2(((c_2*v_1.x)-(s_1*v_1.y)),((s_1*v_1.x)+(c_2*v_1.y)));
}
float ease(float x){
float t_2=clamp(x,0.0,1.0);
return(((t_2*t_2)*t_2)*((t_2*((t_2*6.0)- 15.0))+10.0));
}
vec3 silk(vec3 p_1,float t,float k){
vec3 q=vec3(0.0);
q=(p_1*((1.0+(0.052*sin((dot(p_1,vec3(-3.6,2.8,4.3))+(t*0.93)))))+(0.046*sin((dot(p_1,vec3(4.9,3.1,-2.2))-(t*1.31))))));
vec3 _e30=q;
vec3 _e33=q;
vec3 _e40=q;
q=(_e30+((k*0.098)*sin(((((_e33.zxy*vec3(6.3,7.4,6.9))+(_e40.yzx*vec3(3.9,2.6,3.3)))+(t*vec3(0.84,1.02,-0.71)))+vec3(5.1,2.7,0.8)))));
vec3 _e62=q;
vec3 _e65=q;
vec3 _e72=q;
q=(_e62+((k*0.058)*sin(((((_e65.yzx*vec3(12.2,10.6,11.3))+(_e72.zxy*4.9))+(t*vec3(-1.33,1.17,1.52)))+vec3(0.4,3.9,1.6)))));
vec3 _e91=q;
vec3 _e94=q;
vec3 _e98=q;
q=(_e91+((k*0.026)*sin((((_e94.zxy*20.0)+(_e98.yzx*9.0))+(t*vec3(1.7,-1.9,1.6))))));
vec3 _e112=q;
return _e112;
}
vec4 strand(uint s,vec4 r,vec2 b,float t_1,float va){
float glow=0.0;
float f_1=float(s);
vec4 _e10=h4_(((s*97u)+4409u));
vec3 o_3=normalize((vec3((cos(((f_1*1.71)+0.3))*1.1),(((1.75*(f_1+0.5))/12.0)- 0.875),(sin(((f_1*1.71)+0.3))*1.1))+(0.16*sin(((t_1*vec3(0.37,0.29,0.41))+(_e10.xyz*6.28))))));
vec3 e=normalize(cross(o_3,vec3(0.21,0.93,0.3)));
float g=((_e10.w*6.28)+(0.34*sin(((t_1*0.43)+f_1))));
vec3 a_1=((e*cos(g))+(cross(o_3,e)*sin(g)));
float w_1=((r.y*2.0)- 1.0);
float arc=(((0.6+(0.24*_e10.x))+(0.07*sin(((t_1*0.8)+(f_1*1.3)))))*w_1);
float bend=((((0.24*((w_1*w_1)- 0.27))*sign((_e10.y - 0.4)))+(0.08*sin((((w_1*3.1)+(t_1*1.05))+(f_1*2.2)))))+(0.022*sin((((w_1*7.6)-(t_1*0.9))+f_1))));
glow=(0.5+(0.5*sin((((t_1*0.88)+(f_1*2.39))+(w_1*0.6)))));
float _e136=glow;
float _e139=glow;
glow=(0.22+((0.78*_e136)*_e139));
float _e154=glow;
float wide=(((0.006+(0.017*r.x))*(0.8+((0.6*w_1)*w_1)))+((1.0 -(va*_e154))*0.033));
float rad=((0.915+(0.068*sin(((f_1*2.9)+(t_1*0.62)))))+(0.052*sin(((w_1*4.2)+f_1))));
float _e201=glow;
return vec4((((rad+((b.y*wide)*0.85))*((o_3*cos(arc))+(a_1*sin(arc))))+(cross(o_3,a_1)*(bend+(b.x*wide)))),((1.0 - smoothstep(0.5,1.0,abs(w_1)))*_e201));
}
B burst(vec3 p_2,vec4 b_1,vec4 r_1,vec4 q_1){
B o_2=B(vec3(0.0),vec3(0.0),0.0);
bool local_2=false;
if(!((b_1.z<=0.0))){
local_2=(b_1.z>6.0);
}else{
local_2=true;
}
bool _e15=local_2;
if(_e15){
B _e16=o_2;
return _e16;
}
vec3 d_1=(p_2 - vec3(b_1.xy,0.3));
float L=length(d_1);
vec3 dir=normalize((d_1+((q_1.xyz - vec3(0.5))*(0.3+(0.75*L)))));
float far=((((0.42+(0.95*r_1.x))+(((3.1*r_1.w)*r_1.w)*r_1.w))*1.25)/(0.5+L));
float t_3=max((b_1.z -(L*0.1)),0.0);
vec2 s0_=vec2(t_3,max((t_3 - 0.022),0.0));
vec2 go=(vec2(1.0)- exp((-(s0_)*3.3)));
float wait=(0.62+(0.7*q_1.w));
float _e78=ease(((s0_.x - wait)/1.75));
float _e85=ease(((s0_.y - wait)/1.75));
vec2 k_1=(go*vec2((1.0 - _e78),(1.0 - _e85)));
vec3 sw=(vec3(sin((((p_2.y*4.3)+(t_3*1.7))+(q_1.x*6.0))),sin((((p_2.z*4.7)-(t_3*1.3))+(q_1.y*6.0))),sin((((p_2.x*4.1)+(t_3*1.1))+(q_1.z*6.0))))*0.2);
o_2.d=(((dir*far)+(sw*(1.0+(far*0.4))))*k_1.x);
o_2.v=((dir*far)*(k_1.x - k_1.y));
float _e145=ease(((t_3 - wait)/1.75));
float a_2=((((1.0 - _e145)*go.x)*0.55)*(r_1.y - 0.15));
vec3 _e158=o_2.d;
vec2 _e160=turn(_e158.xy,a_2);
float _e163=o_2.d.z;
o_2.d=vec3(_e160,_e163);
o_2.heat=((exp((-(t_3)*2.1))*exp((-(L)*0.85)))*step(0.0001,t_3));
B _e178=o_2;
return _e178;
}
float wave(vec2 w,vec4 b_2){
bool local_3=false;
if(!((b_2.z<=0.0))){
local_3=(b_2.z>1.4);
}else{
local_3=true;
}
bool _e12=local_3;
if(_e12){
return 0.0;
}
float d_2=length((w - b_2.xy));
float r_2=(3.1*(1.0 - exp((-(b_2.z)*1.9))));
float e_1=((d_2 - r_2)/(0.03+(r_2*0.05)));
return(((exp((-(e_1)*e_1))*0.34)*exp((-(b_2.z)*3.4)))+((exp(((-(d_2)*d_2)*7.0))*exp((-(b_2.z)*7.0)))*0.55));
}
float gone(vec4 b_3){
float _e13=ease(((b_3.z - 1.0)/1.9));
return((b_3.z>0.0)?((1.0 - exp((-(b_3.z)*5.0)))*(1.0 - _e13)):0.0);
}
void main(){
D d=D(gl_FragCoord,_vs2fs_location0,_vs2fs_location1,_vs2fs_location2);
vec2 q_2=vec2(max((abs(d.k.x)- d.l),0.0),d.k.y);
_fs2p_location0=vec4((d.c*smoothstep(1.0,0.16,length(q_2))),0.0);
return;
}`,vb:`#version 300 es
precision highp float;
precision highp int;
struct Frame{
vec4 view;
vec4 flux;
vec4 pose;
vec4 probe;
vec4 gate;
vec4 pulse[4];
vec4 ring;
uvec4 word;
};
struct B{
vec3 d;
vec3 v;
float heat;
};
struct D{
vec4 p;
vec2 k;
vec3 c;
float l;
};
struct F{
vec4 p;
vec2 q;
};
const uint SLOTS=377u;
layout(std140)uniform Frame_block_0Vertex{Frame _group_0_binding_0_vs;};
smooth out vec2 _vs2fs_location0;
vec4 h4_(uint n_1){
uvec4 v=uvec4(0u);
v=((uvec4(n_1,((n_1*747796405u)+1u),((n_1^(n_1>>7u))^2654435769u),((n_1+13u)*2891336453u))*1664525u)+uvec4(1013904223u));
uint _e22=v.x;
uint _e24=v.y;
uint _e26=v.w;
v.x=(_e22+(_e24*_e26));
uint _e30=v.y;
uint _e32=v.z;
uint _e34=v.x;
v.y=(_e30+(_e32*_e34));
uint _e38=v.z;
uint _e40=v.x;
uint _e42=v.y;
v.z=(_e38+(_e40*_e42));
uint _e46=v.w;
uint _e48=v.y;
uint _e50=v.z;
v.w=(_e46+(_e48*_e50));
uvec4 _e53=v;
uvec4 _e54=v;
v=(_e53^(_e54>>uvec4(16u)));
uint _e60=v.x;
uint _e62=v.y;
uint _e64=v.w;
v.x=(_e60+(_e62*_e64));
uint _e68=v.y;
uint _e70=v.z;
uint _e72=v.x;
v.y=(_e68+(_e70*_e72));
uint _e76=v.z;
uint _e78=v.x;
uint _e80=v.y;
v.z=(_e76+(_e78*_e80));
uint _e84=v.w;
uint _e86=v.y;
uint _e88=v.z;
v.w=(_e84+(_e86*_e88));
uvec4 _e91=v;
return(vec4((_e91>>uvec4(8u)))/vec4(16777216.0));
}
vec2 turn(vec2 v_1,float a){
float c_2=cos(a);
float s_1=sin(a);
return vec2(((c_2*v_1.x)-(s_1*v_1.y)),((s_1*v_1.x)+(c_2*v_1.y)));
}
float ease(float x){
float t_2=clamp(x,0.0,1.0);
return(((t_2*t_2)*t_2)*((t_2*((t_2*6.0)- 15.0))+10.0));
}
vec3 silk(vec3 p_1,float t,float k){
vec3 q=vec3(0.0);
q=(p_1*((1.0+(0.052*sin((dot(p_1,vec3(-3.6,2.8,4.3))+(t*0.93)))))+(0.046*sin((dot(p_1,vec3(4.9,3.1,-2.2))-(t*1.31))))));
vec3 _e30=q;
vec3 _e33=q;
vec3 _e40=q;
q=(_e30+((k*0.098)*sin(((((_e33.zxy*vec3(6.3,7.4,6.9))+(_e40.yzx*vec3(3.9,2.6,3.3)))+(t*vec3(0.84,1.02,-0.71)))+vec3(5.1,2.7,0.8)))));
vec3 _e62=q;
vec3 _e65=q;
vec3 _e72=q;
q=(_e62+((k*0.058)*sin(((((_e65.yzx*vec3(12.2,10.6,11.3))+(_e72.zxy*4.9))+(t*vec3(-1.33,1.17,1.52)))+vec3(0.4,3.9,1.6)))));
vec3 _e91=q;
vec3 _e94=q;
vec3 _e98=q;
q=(_e91+((k*0.026)*sin((((_e94.zxy*20.0)+(_e98.yzx*9.0))+(t*vec3(1.7,-1.9,1.6))))));
vec3 _e112=q;
return _e112;
}
vec4 strand(uint s,vec4 r,vec2 b,float t_1,float va){
float glow=0.0;
float f_1=float(s);
vec4 _e10=h4_(((s*97u)+4409u));
vec3 o_3=normalize((vec3((cos(((f_1*1.71)+0.3))*1.1),(((1.75*(f_1+0.5))/12.0)- 0.875),(sin(((f_1*1.71)+0.3))*1.1))+(0.16*sin(((t_1*vec3(0.37,0.29,0.41))+(_e10.xyz*6.28))))));
vec3 e=normalize(cross(o_3,vec3(0.21,0.93,0.3)));
float g=((_e10.w*6.28)+(0.34*sin(((t_1*0.43)+f_1))));
vec3 a_1=((e*cos(g))+(cross(o_3,e)*sin(g)));
float w_1=((r.y*2.0)- 1.0);
float arc=(((0.6+(0.24*_e10.x))+(0.07*sin(((t_1*0.8)+(f_1*1.3)))))*w_1);
float bend=((((0.24*((w_1*w_1)- 0.27))*sign((_e10.y - 0.4)))+(0.08*sin((((w_1*3.1)+(t_1*1.05))+(f_1*2.2)))))+(0.022*sin((((w_1*7.6)-(t_1*0.9))+f_1))));
glow=(0.5+(0.5*sin((((t_1*0.88)+(f_1*2.39))+(w_1*0.6)))));
float _e136=glow;
float _e139=glow;
glow=(0.22+((0.78*_e136)*_e139));
float _e154=glow;
float wide=(((0.006+(0.017*r.x))*(0.8+((0.6*w_1)*w_1)))+((1.0 -(va*_e154))*0.033));
float rad=((0.915+(0.068*sin(((f_1*2.9)+(t_1*0.62)))))+(0.052*sin(((w_1*4.2)+f_1))));
float _e201=glow;
return vec4((((rad+((b.y*wide)*0.85))*((o_3*cos(arc))+(a_1*sin(arc))))+(cross(o_3,a_1)*(bend+(b.x*wide)))),((1.0 - smoothstep(0.5,1.0,abs(w_1)))*_e201));
}
B burst(vec3 p_2,vec4 b_1,vec4 r_1,vec4 q_1){
B o_2=B(vec3(0.0),vec3(0.0),0.0);
bool local_2=false;
if(!((b_1.z<=0.0))){
local_2=(b_1.z>6.0);
}else{
local_2=true;
}
bool _e15=local_2;
if(_e15){
B _e16=o_2;
return _e16;
}
vec3 d_1=(p_2 - vec3(b_1.xy,0.3));
float L=length(d_1);
vec3 dir=normalize((d_1+((q_1.xyz - vec3(0.5))*(0.3+(0.75*L)))));
float far=((((0.42+(0.95*r_1.x))+(((3.1*r_1.w)*r_1.w)*r_1.w))*1.25)/(0.5+L));
float t_3=max((b_1.z -(L*0.1)),0.0);
vec2 s0_=vec2(t_3,max((t_3 - 0.022),0.0));
vec2 go=(vec2(1.0)- exp((-(s0_)*3.3)));
float wait=(0.62+(0.7*q_1.w));
float _e78=ease(((s0_.x - wait)/1.75));
float _e85=ease(((s0_.y - wait)/1.75));
vec2 k_1=(go*vec2((1.0 - _e78),(1.0 - _e85)));
vec3 sw=(vec3(sin((((p_2.y*4.3)+(t_3*1.7))+(q_1.x*6.0))),sin((((p_2.z*4.7)-(t_3*1.3))+(q_1.y*6.0))),sin((((p_2.x*4.1)+(t_3*1.1))+(q_1.z*6.0))))*0.2);
o_2.d=(((dir*far)+(sw*(1.0+(far*0.4))))*k_1.x);
o_2.v=((dir*far)*(k_1.x - k_1.y));
float _e145=ease(((t_3 - wait)/1.75));
float a_2=((((1.0 - _e145)*go.x)*0.55)*(r_1.y - 0.15));
vec3 _e158=o_2.d;
vec2 _e160=turn(_e158.xy,a_2);
float _e163=o_2.d.z;
o_2.d=vec3(_e160,_e163);
o_2.heat=((exp((-(t_3)*2.1))*exp((-(L)*0.85)))*step(0.0001,t_3));
B _e178=o_2;
return _e178;
}
vec2 slotAt(uint i_1){
float _e7=_group_0_binding_0_vs.gate.z;
float a_3=((float(i_1)*2.3999631)+_e7);
return((vec2(cos(a_3),sin(a_3))*sqrt(((float(i_1)+0.6)/377.0)))*1.12);
}
float carrier(uint i_2){
uint _e8=_group_0_binding_0_vs.word[((i_2>>5u)&3u)];
uint bit=((_e8>>(i_2&31u))&1u);
uint _e21=(i_2*5u);
float hz=(((bit==1u)? 600.0:480.0)+(float((3u+(_e21 - 4u*(_e21/4u))))*0.0625));
float _e32=_group_0_binding_0_vs.gate.y;
return cos((6.2831855*fract(((hz*_e32)+(float(i_2)*0.618034)))));
}
float wave(vec2 w,vec4 b_2){
bool local_3=false;
if(!((b_2.z<=0.0))){
local_3=(b_2.z>1.4);
}else{
local_3=true;
}
bool _e12=local_3;
if(_e12){
return 0.0;
}
float d_2=length((w - b_2.xy));
float r_2=(3.1*(1.0 - exp((-(b_2.z)*1.9))));
float e_1=((d_2 - r_2)/(0.03+(r_2*0.05)));
return(((exp((-(e_1)*e_1))*0.34)*exp((-(b_2.z)*3.4)))+((exp(((-(d_2)*d_2)*7.0))*exp((-(b_2.z)*7.0)))*0.55));
}
float gone(vec4 b_3){
float _e13=ease(((b_3.z - 1.0)/1.9));
return((b_3.z>0.0)?((1.0 - exp((-(b_3.z)*5.0)))*(1.0 - _e13)):0.0);
}
void main(){
uint i=uint(gl_VertexID);
F o_1=F(vec4(0.0),vec2(0.0));
vec2 p_3=((vec2(float(((i<<1u)&2u)),float((i&2u)))*2.0)- vec2(1.0));
o_1.p=vec4(p_3,0.0,1.0);
float _e25=_group_0_binding_0_vs.view.x;
float _e30=_group_0_binding_0_vs.view.y;
o_1.q=vec2(((p_3.x*_e25)/_e30),p_3.y);
F _e34=o_1;
gl_Position=_e34.p;
_vs2fs_location0=_e34.q;
return;
}`,fb:`#version 300 es
precision highp float;
precision highp int;
struct Frame{
vec4 view;
vec4 flux;
vec4 pose;
vec4 probe;
vec4 gate;
vec4 pulse[4];
vec4 ring;
uvec4 word;
};
struct B{
vec3 d;
vec3 v;
float heat;
};
struct D{
vec4 p;
vec2 k;
vec3 c;
float l;
};
struct F{
vec4 p;
vec2 q;
};
const uint SLOTS=377u;
layout(std140)uniform Frame_block_0Fragment{Frame _group_0_binding_0_fs;};
smooth in vec2 _vs2fs_location0;
layout(location=0)out vec4 _fs2p_location0;
vec4 h4_(uint n_1){
uvec4 v=uvec4(0u);
v=((uvec4(n_1,((n_1*747796405u)+1u),((n_1^(n_1>>7u))^2654435769u),((n_1+13u)*2891336453u))*1664525u)+uvec4(1013904223u));
uint _e22=v.x;
uint _e24=v.y;
uint _e26=v.w;
v.x=(_e22+(_e24*_e26));
uint _e30=v.y;
uint _e32=v.z;
uint _e34=v.x;
v.y=(_e30+(_e32*_e34));
uint _e38=v.z;
uint _e40=v.x;
uint _e42=v.y;
v.z=(_e38+(_e40*_e42));
uint _e46=v.w;
uint _e48=v.y;
uint _e50=v.z;
v.w=(_e46+(_e48*_e50));
uvec4 _e53=v;
uvec4 _e54=v;
v=(_e53^(_e54>>uvec4(16u)));
uint _e60=v.x;
uint _e62=v.y;
uint _e64=v.w;
v.x=(_e60+(_e62*_e64));
uint _e68=v.y;
uint _e70=v.z;
uint _e72=v.x;
v.y=(_e68+(_e70*_e72));
uint _e76=v.z;
uint _e78=v.x;
uint _e80=v.y;
v.z=(_e76+(_e78*_e80));
uint _e84=v.w;
uint _e86=v.y;
uint _e88=v.z;
v.w=(_e84+(_e86*_e88));
uvec4 _e91=v;
return(vec4((_e91>>uvec4(8u)))/vec4(16777216.0));
}
vec2 turn(vec2 v_1,float a){
float c_2=cos(a);
float s_1=sin(a);
return vec2(((c_2*v_1.x)-(s_1*v_1.y)),((s_1*v_1.x)+(c_2*v_1.y)));
}
float ease(float x){
float t_2=clamp(x,0.0,1.0);
return(((t_2*t_2)*t_2)*((t_2*((t_2*6.0)- 15.0))+10.0));
}
vec3 silk(vec3 p_1,float t,float k){
vec3 q=vec3(0.0);
q=(p_1*((1.0+(0.052*sin((dot(p_1,vec3(-3.6,2.8,4.3))+(t*0.93)))))+(0.046*sin((dot(p_1,vec3(4.9,3.1,-2.2))-(t*1.31))))));
vec3 _e30=q;
vec3 _e33=q;
vec3 _e40=q;
q=(_e30+((k*0.098)*sin(((((_e33.zxy*vec3(6.3,7.4,6.9))+(_e40.yzx*vec3(3.9,2.6,3.3)))+(t*vec3(0.84,1.02,-0.71)))+vec3(5.1,2.7,0.8)))));
vec3 _e62=q;
vec3 _e65=q;
vec3 _e72=q;
q=(_e62+((k*0.058)*sin(((((_e65.yzx*vec3(12.2,10.6,11.3))+(_e72.zxy*4.9))+(t*vec3(-1.33,1.17,1.52)))+vec3(0.4,3.9,1.6)))));
vec3 _e91=q;
vec3 _e94=q;
vec3 _e98=q;
q=(_e91+((k*0.026)*sin((((_e94.zxy*20.0)+(_e98.yzx*9.0))+(t*vec3(1.7,-1.9,1.6))))));
vec3 _e112=q;
return _e112;
}
vec4 strand(uint s,vec4 r,vec2 b,float t_1,float va){
float glow=0.0;
float f_1=float(s);
vec4 _e10=h4_(((s*97u)+4409u));
vec3 o_3=normalize((vec3((cos(((f_1*1.71)+0.3))*1.1),(((1.75*(f_1+0.5))/12.0)- 0.875),(sin(((f_1*1.71)+0.3))*1.1))+(0.16*sin(((t_1*vec3(0.37,0.29,0.41))+(_e10.xyz*6.28))))));
vec3 e=normalize(cross(o_3,vec3(0.21,0.93,0.3)));
float g=((_e10.w*6.28)+(0.34*sin(((t_1*0.43)+f_1))));
vec3 a_1=((e*cos(g))+(cross(o_3,e)*sin(g)));
float w_1=((r.y*2.0)- 1.0);
float arc=(((0.6+(0.24*_e10.x))+(0.07*sin(((t_1*0.8)+(f_1*1.3)))))*w_1);
float bend=((((0.24*((w_1*w_1)- 0.27))*sign((_e10.y - 0.4)))+(0.08*sin((((w_1*3.1)+(t_1*1.05))+(f_1*2.2)))))+(0.022*sin((((w_1*7.6)-(t_1*0.9))+f_1))));
glow=(0.5+(0.5*sin((((t_1*0.88)+(f_1*2.39))+(w_1*0.6)))));
float _e136=glow;
float _e139=glow;
glow=(0.22+((0.78*_e136)*_e139));
float _e154=glow;
float wide=(((0.006+(0.017*r.x))*(0.8+((0.6*w_1)*w_1)))+((1.0 -(va*_e154))*0.033));
float rad=((0.915+(0.068*sin(((f_1*2.9)+(t_1*0.62)))))+(0.052*sin(((w_1*4.2)+f_1))));
float _e201=glow;
return vec4((((rad+((b.y*wide)*0.85))*((o_3*cos(arc))+(a_1*sin(arc))))+(cross(o_3,a_1)*(bend+(b.x*wide)))),((1.0 - smoothstep(0.5,1.0,abs(w_1)))*_e201));
}
B burst(vec3 p_2,vec4 b_1,vec4 r_1,vec4 q_1){
B o_2=B(vec3(0.0),vec3(0.0),0.0);
bool local_2=false;
if(!((b_1.z<=0.0))){
local_2=(b_1.z>6.0);
}else{
local_2=true;
}
bool _e15=local_2;
if(_e15){
B _e16=o_2;
return _e16;
}
vec3 d_1=(p_2 - vec3(b_1.xy,0.3));
float L=length(d_1);
vec3 dir=normalize((d_1+((q_1.xyz - vec3(0.5))*(0.3+(0.75*L)))));
float far=((((0.42+(0.95*r_1.x))+(((3.1*r_1.w)*r_1.w)*r_1.w))*1.25)/(0.5+L));
float t_3=max((b_1.z -(L*0.1)),0.0);
vec2 s0_=vec2(t_3,max((t_3 - 0.022),0.0));
vec2 go=(vec2(1.0)- exp((-(s0_)*3.3)));
float wait=(0.62+(0.7*q_1.w));
float _e78=ease(((s0_.x - wait)/1.75));
float _e85=ease(((s0_.y - wait)/1.75));
vec2 k_1=(go*vec2((1.0 - _e78),(1.0 - _e85)));
vec3 sw=(vec3(sin((((p_2.y*4.3)+(t_3*1.7))+(q_1.x*6.0))),sin((((p_2.z*4.7)-(t_3*1.3))+(q_1.y*6.0))),sin((((p_2.x*4.1)+(t_3*1.1))+(q_1.z*6.0))))*0.2);
o_2.d=(((dir*far)+(sw*(1.0+(far*0.4))))*k_1.x);
o_2.v=((dir*far)*(k_1.x - k_1.y));
float _e145=ease(((t_3 - wait)/1.75));
float a_2=((((1.0 - _e145)*go.x)*0.55)*(r_1.y - 0.15));
vec3 _e158=o_2.d;
vec2 _e160=turn(_e158.xy,a_2);
float _e163=o_2.d.z;
o_2.d=vec3(_e160,_e163);
o_2.heat=((exp((-(t_3)*2.1))*exp((-(L)*0.85)))*step(0.0001,t_3));
B _e178=o_2;
return _e178;
}
vec2 slotAt(uint i_1){
float _e7=_group_0_binding_0_fs.gate.z;
float a_3=((float(i_1)*2.3999631)+_e7);
return((vec2(cos(a_3),sin(a_3))*sqrt(((float(i_1)+0.6)/377.0)))*1.12);
}
float carrier(uint i_2){
uint _e8=_group_0_binding_0_fs.word[((i_2>>5u)&3u)];
uint bit=((_e8>>(i_2&31u))&1u);
uint _e21=(i_2*5u);
float hz=(((bit==1u)? 600.0:480.0)+(float((3u+(_e21 - 4u*(_e21/4u))))*0.0625));
float _e32=_group_0_binding_0_fs.gate.y;
return cos((6.2831855*fract(((hz*_e32)+(float(i_2)*0.618034)))));
}
float wave(vec2 w,vec4 b_2){
bool local_3=false;
if(!((b_2.z<=0.0))){
local_3=(b_2.z>1.4);
}else{
local_3=true;
}
bool _e12=local_3;
if(_e12){
return 0.0;
}
float d_2=length((w - b_2.xy));
float r_2=(3.1*(1.0 - exp((-(b_2.z)*1.9))));
float e_1=((d_2 - r_2)/(0.03+(r_2*0.05)));
return(((exp((-(e_1)*e_1))*0.34)*exp((-(b_2.z)*3.4)))+((exp(((-(d_2)*d_2)*7.0))*exp((-(b_2.z)*7.0)))*0.55));
}
float gone(vec4 b_3){
float _e13=ease(((b_3.z - 1.0)/1.9));
return((b_3.z>0.0)?((1.0 - exp((-(b_3.z)*5.0)))*(1.0 - _e13)):0.0);
}
void main(){
F f=F(gl_FragCoord,_vs2fs_location0);
vec3 c_1=vec3(0.0);
vec4 _e4=_group_0_binding_0_fs.pose;
float _e10=_group_0_binding_0_fs.flux.z;
vec2 w_2=((f.q - _e4.zw)/vec2(_e10));
float l=length(w_2);
float _e17=_group_0_binding_0_fs.gate.x;
float _e22=ease(((_e17*1.4)- 0.3));
vec4 _e26=_group_0_binding_0_fs.pulse[0];
float _e27=gone(_e26);
vec4 _e31=_group_0_binding_0_fs.pulse[1];
float _e32=gone(_e31);
vec4 _e37=_group_0_binding_0_fs.pulse[2];
float _e38=gone(_e37);
vec4 _e42=_group_0_binding_0_fs.pulse[3];
float _e43=gone(_e42);
float loose=clamp(max(max(_e27,_e32),max(_e38,_e43)),0.0,1.0);
c_1=((((vec3(0.01,0.04,0.105)*exp(((-(l)*l)*1.1)))+(vec3(0.002,0.008,0.026)*exp((-(l)*0.9))))*_e22)*(1.0 -(0.72*loose)));
vec3 _e76=c_1;
vec4 _e84=_group_0_binding_0_fs.pulse[0];
float _e85=wave(w_2,_e84);
vec4 _e89=_group_0_binding_0_fs.pulse[1];
float _e90=wave(w_2,_e89);
vec4 _e95=_group_0_binding_0_fs.pulse[2];
float _e96=wave(w_2,_e95);
vec4 _e101=_group_0_binding_0_fs.pulse[3];
float _e102=wave(w_2,_e101);
float _e108=_group_0_binding_0_fs.view.w;
c_1=(_e76+((vec3(0.45,0.82,1.0)*(((_e85+_e90)+_e96)+_e102))*(1.0+(_e108*0.6))));
vec4 _e117=_group_0_binding_0_fs.ring;
float _e124=_group_0_binding_0_fs.ring.z;
float e_2=((length((w_2 - _e117.xy))- _e124)/0.012);
vec3 _e128=c_1;
float _e140=_group_0_binding_0_fs.ring.w;
c_1=(_e128+((vec3(0.7,0.92,1.0)*exp((-(e_2)*e_2)))*_e140));
vec4 _e145=_group_0_binding_0_fs.probe;
vec4 _e150=_group_0_binding_0_fs.probe;
float _e158=_group_0_binding_0_fs.probe.w;
float _e162=_group_0_binding_0_fs.probe.w;
float s_2=(1.0 - exp(((-(dot((w_2 - _e145.xy),(w_2 - _e150.xy)))/(_e158*_e162))*1.4)));
vec3 _e170=c_1;
float _e174=_group_0_binding_0_fs.probe.z;
c_1=(_e170*mix(1.0,s_2,(_e174*0.75)));
float j=fract((52.982918*fract(dot(floor(f.p.xy),vec2(0.06711056,0.00583715)))));
vec3 _e191=c_1;
_fs2p_location0=vec4((max(_e191,vec3(0.0))+vec3(((j - 0.5)/255.0))),1.0);
return;
}`}},E=(t,_=0,o=1)=>Math.min(o,Math.max(_,t)),ve=(t,_,o)=>t+(_-t)*o,le=t=>(t=E(t),t*t*t*(t*(t*6-15)+10)),Z=176,re=480,ue=600,ie=(t,_,o)=>{const v=2*Math.cos(2*Math.PI*o/_);let l=0,s=0;for(const f of t){const g=f+v*l-s;s=l,l=g}return l*l+s*s-v*l*s};export const demod=(t,_=108e3)=>{const o=new Uint32Array(4);return t.forEach((v,l)=>{ie(v,_,ue)>ie(v,_,re)&&(o[l>>5]|=1<<(l&31))}),o};async function fe(t){const _=await navigator.gpu?.requestAdapter({powerPreference:"high-performance"}).catch(()=>null),o=_&&await _.requestDevice().catch(()=>null),v=o&&t.getContext("webgpu");if(!v)return null;let l=navigator.gpu.getPreferredCanvasFormat(),s=0;if(matchMedia("(dynamic-range: high)").matches)try{v.configure({device:o,format:"rgba16float",colorSpace:"srgb",toneMapping:{mode:"extended"},alphaMode:"opaque"}),v.getConfiguration?.()?.toneMapping?.mode==="extended"&&(l="rgba16float",s=1.2)}catch{}s||v.configure({device:o,format:l,alphaMode:"opaque"});const f=new Promise(q=>o.addEventListener("uncapturederror",e=>{q(e.error)})),g=o.createShaderModule({code:O.wgsl}),u=GPUShaderStage.VERTEX|GPUShaderStage.FRAGMENT,i=o.createBindGroupLayout({entries:[{binding:0,visibility:u,buffer:{}}]}),m=o.createPipelineLayout({bindGroupLayouts:[i]}),d={srcFactor:"one",dstFactor:"one"},B=(q,e,r,p)=>o.createRenderPipelineAsync({layout:m,vertex:{module:g,entryPoint:q},fragment:{module:g,entryPoint:e,targets:[{format:l,blend:p}]},primitive:{topology:r}}),[D,C]=await Promise.all([B("vb","fb","triangle-list"),B("vs","fs","triangle-strip",{color:d,alpha:d})]),F=o.createBuffer({size:Z,usage:GPUBufferUsage.UNIFORM|GPUBufferUsage.COPY_DST}),k=o.createBindGroup({layout:i,entries:[{binding:0,resource:{buffer:F}}]});let R=0;return{hdr:s,name:"WebGPU",lost:Promise.race([o.lost,f]),busy:()=>R>1,end(){o.destroy()},draw(q,e){o.queue.writeBuffer(F,0,q);const r=o.createCommandEncoder(),p=r.beginRenderPass({colorAttachments:[{view:v.getCurrentTexture().createView(),loadOp:"clear",clearValue:[0,0,0,1],storeOp:"store"}]});p.setBindGroup(0,k),p.setPipeline(D),p.draw(3),p.setPipeline(C),p.draw(4,e),p.end(),o.queue.submit([r.finish()]),R++,o.queue.onSubmittedWorkDone().catch(()=>{}).then(()=>{R--})}}}function pe(t){const _=t.getContext("webgl2",{alpha:!1,antialias:!1,powerPreference:"high-performance"});if(!_)return null;const o=(f,g)=>{const u=_.createProgram();for(const[i,m]of[[_.VERTEX_SHADER,f],[_.FRAGMENT_SHADER,g]]){const d=_.createShader(i);_.shaderSource(d,m),_.compileShader(d),_.attachShader(u,d)}if(_.linkProgram(u),!_.getProgramParameter(u,_.LINK_STATUS))return null;for(let i=0;i<_.getProgramParameter(u,_.ACTIVE_UNIFORM_BLOCKS);i++)_.uniformBlockBinding(u,i,0);return u},v=o(O.gl.vb,O.gl.fb),l=o(O.gl.vs,O.gl.fs);if(!v||!l)return null;const s=_.createBuffer();return _.bindBufferBase(_.UNIFORM_BUFFER,0,s),_.bufferData(_.UNIFORM_BUFFER,Z,_.DYNAMIC_DRAW),_.bindVertexArray(_.createVertexArray()),_.blendFunc(_.ONE,_.ONE),{hdr:0,name:"WebGL 2",lost:new Promise(f=>t.addEventListener("webglcontextlost",f,{once:!0})),end(){_.getExtension("WEBGL_lose_context")?.loseContext()},draw(f,g){_.viewport(0,0,t.width,t.height),_.bufferSubData(_.UNIFORM_BUFFER,0,f),_.disable(_.BLEND),_.useProgram(v),_.drawArrays(_.TRIANGLES,0,3),_.enable(_.BLEND),_.useProgram(l),_.drawArraysInstanced(_.TRIANGLE_STRIP,0,4,g)}}}export default async function xe(t,_={}){_={};let o=t.querySelector("canvas"),v=_.gl?null:await fe(o).catch(()=>null);if(!v){const n=o.cloneNode();o.replaceWith(n),o=n,v=pe(o)}if(!v)return null;let l=!0,s=0,f=!1;v.lost.then(()=>{l&&(l=!1,cancelAnimationFrame(s),t.classList.add("off"))});const g=matchMedia("(prefers-reduced-motion: reduce)").matches;let u=1,i=1,m=1,d=.6,B=1.26,D=0,C=0,F=_.scale||1,k=_.count||(innerWidth>1068&&v.name==="WebGPU"?3e5:19e4);function R(){const n=Math.min(devicePixelRatio||1,2.5),a=Math.min(1,Math.sqrt(3e6/(u*i*n*n)))*F,c=Math.max(2,Math.round(u*n*a)),x=Math.max(2,Math.round(i*n*a));(o.width!==c||o.height!==x)&&(o.width=c,o.height=x)}function q(){u=t.clientWidth,i=t.clientHeight,m=u/i;const n=t.querySelector(".say"),a=n?i-n.offsetTop:i*.3,c=i-a;d=Math.min(m*.76,c/i*.8,.66),C=1-c/i*1.04,D=0,B=Math.min(1.26,(c/i*.96-.035)/(1.2*d)),R()}const e={x:0,y:0,tx:0,ty:0,on:0,to:0,r:.36,down:0,sx:0,sy:0,moved:0,mouse:!1},r={x:0,y:0,vx:0,vy:0},p=[];let J=0,Q=0,$=-9,I=-1e9,A=!0,U=0,b=null,h=null,w=0;const j=new Float32Array(Z/4),N=new Uint32Array(j.buffer,160,4);crypto.getRandomValues(N);const K=n=>{const a=t.getBoundingClientRect();return[(((n.clientX-a.left)/u*2-1)*m-D)/d,(1-(n.clientY-a.top)/i*2-C)/d]},S=n=>{t.dataset.state!==n&&(t.dataset.state=n)};function y(n,a,c){p.push([n,a,w,Math.random()*100]),p.length>4&&p.shift(),Q=ee(),J++,$=w,crypto.getRandomValues(N),c&&(I=w,A=!1,t.dataset.tried="1"),S("burst"),clearTimeout(y.a),clearTimeout(y.b),y.a=setTimeout(()=>S("again"),2300),y.b=setTimeout(()=>S("idle"),6200)}const ee=()=>ve(Q,J,le((w-$)/1.3)),ne=n=>n.target.closest?.("a,button:not([data-stage])");t.addEventListener("pointerdown",n=>{if(ne(n))return;const[a,c]=K(n);Object.assign(e,{tx:a,ty:c,sx:n.clientX,sy:n.clientY,down:w,moved:0,mouse:n.pointerType==="mouse",held:!0}),e.on<.05&&(e.x=a,e.y=c),b=null,h=null,I=w}),t.addEventListener("pointermove",n=>{const a=n.pointerType==="mouse";if(!e.held&&!a)return;const[c,x]=K(n);e.on<.02&&!e.held&&(e.x=c,e.y=x),e.held&&(e.moved=Math.max(e.moved,Math.hypot(n.clientX-e.sx,n.clientY-e.sy)),r.vx+=(c-e.tx)*1.1,r.vy-=(x-e.ty)*.7),e.tx=c,e.ty=x,a&&(e.mouse=!0,e.over=Math.hypot(c,x)<1.7,e.over&&(I=w,b=null))});const _e=n=>{if(e.held&&(e.held=!1,n.type==="pointerup"&&w-e.down<.3&&e.moved<12)){const[a,c]=K(n);y(a,c,!0)}};addEventListener("pointerup",_e),addEventListener("pointercancel",_e),t.addEventListener("pointerleave",()=>{e.over=!1}),t.addEventListener("keydown",n=>{(n.key==="Enter"||n.key===" ")&&(n.preventDefault(),y(.1,.1,!0))}),t.addEventListener("contextmenu",n=>{ne(n)||n.preventDefault()});function X(n){const a=n-Math.max(I,U+2.4);if(a<0||e.held||e.over)return;const c=A?[.6,4.4,8.2]:[12,1e9,1e9],x=A?13:15,T=a%x;!g&&!b&&T>c[0]&&T<c[0]+.2&&(b={t:n,a:Math.random()*6.3,d:2.3}),!h&&T>(A?c[1]:14.2)&&T<(A?c[1]:14.2)+.2&&(h={t:n,x:.12,y:-.1}),!g&&A&&!X.done&&a>c[2]&&(X.done=!0,h=null,y(.12,-.1,!1))}function se(n,a,c){w=n;let x=[0,0,0,0],T=c?c.come??1:E((n-U)/2.6),ae=c?c.bursts||[]:p,ce=c?c.epoch||0:ee();if(c){const z=c.finger||[0,0,0,.36];e.x=z[0],e.y=z[1],e.on=z[2],e.r=Math.min(z[3]||.36,B),c.ring&&(x=c.ring),N.set(c.word||[2654435769,2135587861,4087136352,1559087156])}else{if(X(n),b){const M=(n-b.t)/b.d;if(M>1)b=null,e.to=0;else{const P=b.a+1.9*(M-.5);e.tx=Math.cos(P)*(.95-1.1*M)+.1,e.ty=Math.sin(P)*.55,e.to=.85*Math.sin(Math.PI*M)**.6}}else e.to=e.held?n-e.down>.11?1:0:e.over?.85:0;const z=1-Math.pow(.8,a*60);e.x+=(e.tx-e.x)*z,e.y+=(e.ty-e.y)*z,e.on+=(e.to-e.on)*(1-Math.pow(e.to>e.on?.84:.92,a*60));const L=e.held&&e.moved<60?E((n-e.down-.35)/1.9):0;if(e.r+=(.34+(B-.34)*le(L)-e.r)*(1-Math.pow(.9,a*60)),e.held&&n-e.down>.32&&e.on>.5?(S("hold"),clearTimeout(y.a),clearTimeout(y.b),t.dataset.held="1",I=n):t.dataset.state==="hold"&&!e.held&&e.on<.3&&S("idle"),r.x+=r.vx*a*3,r.y+=r.vy*a*3,r.vx*=Math.pow(.94,a*60),r.vy*=Math.pow(.94,a*60),r.y+=(0-r.y)*(1-Math.pow(.985,a*60)),h){const M=(n-h.t)/1.5;if(M>2.2)h=null;else{const P=M%1.1;x=[h.x,h.y,.1+.42*(1-Math.pow(1-E(P),3)),.5*Math.sin(Math.PI*E(P))*(1-E(P)*.5)]}}}const H=n+ce*37.7,W=z=>{const L=ae[ae.length-1-z];return L?[L[0],L[1],n-L[2],L[3]||0]:[0,0,0,0]};j.set([o.width,o.height,n,v.hdr,H%6e3,.6+.25*Math.sin(H*.47+.6)+.13*Math.sin(H*1.13+1.9),d,m,r.x+ce*.9,r.y,D,C,e.x,e.y,e.on,e.r,T,Math.floor(n*120+1e-6)/120%16,n*.03%(Math.PI*2),_.grain||Math.sqrt(19e4/k),...W(0),...W(1),...W(2),...W(3),...x])}let Y=0,V=0,G=0,te=!_.scale;const oe=n=>{if(s=requestAnimationFrame(oe),v.busy?.())return;const a=Math.min((n-(Y||n))/1e3,.1);Y=n,te&&a>0&&(++G>20&&(V=ve(V||a,a,.05)),G>70&&(G=0,V>.0225&&(F>.62?(F*=.84,R()):k>9e4?k=Math.round(k*.72):te=!1),V=0)),se(w+a,a),v.draw(j,k)};return q(),S("idle"),new ResizeObserver(()=>l&&q()).observe(t),new IntersectionObserver(n=>{const a=n.at(-1).intersectionRatio>.02;cancelAnimationFrame(s),s=0,l&&a&&(Y=0,G=0,s=requestAnimationFrame(oe)),l&&!f&&n.at(-1).intersectionRatio>.35&&(f=!0,U=w,t.classList.add("ready")),f||(U=w+1e3)},{threshold:[0,.03,.36]}).observe(t),{boom:y,demod,word:N}}
