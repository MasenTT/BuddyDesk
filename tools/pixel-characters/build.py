import base64, collections, json, pathlib, math, struct, zipfile, zlib, hashlib
import sys
SCRIPT=pathlib.Path(__file__).resolve().parent
if len(sys.argv)!=2:
    raise SystemExit("用法: python3 tools/pixel-characters/build.py 输出目录")
ROOT=pathlib.Path(sys.argv[1]).resolve(); ROOT.mkdir(parents=True,exist_ok=True)
W,H=44,38
INK="343046"; CREAM="ffebce"; LEAF="629269"; LEAF2="a4bb73"; PINK="e39bab"; WHITE="fff4df"
spec=[]; category=None
for row in (SCRIPT/'designs.txt').read_text().splitlines():
 row=row.strip()
 if not row or row.startswith('#'):continue
 if '|' not in row:category=row;continue
 id,name,c,d,shape,m=row.split('|');spec.append((id,name,category,c,d,shape,m[2:]))
import re
assert spec and len({p[0] for p in spec})==len(spec), "角色清单不能为空且 ID 不得重复"
assert all(re.fullmatch(r"[a-z0-9]+(?:-[a-z0-9]+)*",p[0]) for p in spec), "非法角色 ID"
assert set(p[2] for p in spec)<=set(("动物","水果","食物","人物")), "未知类别"
from runpy import run_path
_extension=run_path(str(SCRIPT/'expansion.py'))
states=[('planning','规划中',[180,200,240,100]),('running','运行中',[150]*4),('waiting','待处理',[170,190,220,100]),('completed','已完成',[160,170,140,200,100]),('failed','执行失败',[125,115,230,100]),('stopped','已停止',[165,200,240,100]),('unknown','状态未知',[180,165,230,100])]
class Raster:
 def __init__(self,w=W,h=H):self.w=w;self.h=h;self.rows=[bytearray(w*4) for _ in range(h)]
 def b(self,x,y,w,h,c):
  assert 0<=x<=self.w-w and 0<=y<=self.h-h and w>0 and h>0,(x,y,w,h)
  px=bytes.fromhex(c+'ff')*w
  for j in range(y,y+h):self.rows[j][x*4:(x+w)*4]=px
 def e(self,x,y,w,h,c):
  for j in range(h):
   valid=[i for i in range(w) if ((2*i+1-w)/w)**2+((2*j+1-h)/h)**2<=1]
   if valid:self.b(x+valid[0],y+j,len(valid),1,c)
 def p(self,pts,c):
  for y in range(min(y for x,y in pts),max(y for x,y in pts)):
   xx=sorted(x+(y+.5-v)*(u-x)/(w-v) for (x,v),(u,w) in zip(pts,pts[1:]+pts[:1]) if (v>y+.5)!=(w>y+.5))
   for a,b in zip(xx[::2],xx[1::2]):
    lo,hi=math.ceil(a-.5),math.ceil(b-.5)
    if hi>lo:self.b(lo,y,hi-lo,1,c)
 def line(self,x,y,u,v,c,w=1):
  n=max(abs(x-u),abs(y-v),1)
  for i in range(n+1):self.b(round(x+(u-x)*i/n),round(y+(v-y)*i/n),w,w,c)
def petmark(R,x,y,p,mode='normal'):
 _,_,cat,c,d,shape,m=p
 def b(X,Y,w,h,col):R.b(x+X,y+Y,w,h,col)
 def e(X,Y,w,h,col):R.e(x+X,y+Y,w,h,col)
 def poly(pts,col):R.p([(x+a,y+b) for a,b in pts],col)
 def l(a,b,u,v,col,w=1):R.line(x+a,y+b,x+u,y+v,col,w)
 def shaded(X,Y,w,h,col,dark=INK):
  e(X,Y,w,h,dark);e(X+1,Y+1,w-2,h-2,col)
 if cat=='人物':
  _extension['human_mark'](R,x,y,p,mode,INK,CREAM)
  return
 if cat=='动物':
  if m in {'cat','dog','fox','wolf','red','tiger','spots','mask','owl'}:
   poly([(1,10),(1,4),(3,2),(7,4),(11,8),(16,3),(19,2),(21,5),(21,11)],INK);poly([(2,9),(2,4),(4,4),(9,8),(17,4),(19,4),(20,6),(20,10)],c)
   b(3,5,2,3,PINK);b(17,5,2,3,PINK)
  if m in {'bear','panda','koala','lion','otter','hamster','hedgehog','deer','giraffe','elephant','hippo','pig','cow','sheep','alpaca','monkey'}:
   ex=0 if m in {'elephant','koala','monkey'} else 2; ew=8 if ex==0 else 5
   shaded(ex,3,ew,8,d if m in {'panda','koala','elephant'} else c);shaded(22-ex-ew,3,ew,8,d if m in {'panda','koala','elephant'} else c)
  if m=='bunny':
   shaded(5,0,5,13,c);shaded(12,0,5,13,c);b(7,2,1,6,PINK);b(14,2,1,6,PINK)
  if m=='lion':shaded(0,4,22,18,d);shaded(2,5,18,15,'bd8556')
  if m=='hedgehog':poly([(0,15),(1,7),(4,8),(6,4),(9,6),(12,3),(14,6),(18,4),(21,8),(22,17),(18,21),(5,21)],d)
  if m in {'deer','giraffe','cow'}:
   l(5,6,5,1,d,2);l(15,6,15,1,d,2)
   if m=='deer':l(5,4,2,2,d);l(16,4,19,2,d)
   else:b(4,1,3,2,d);b(15,1,3,2,d)
  if m=='axolotl':
   for yy in (6,9,12):l(4,11,0,yy,d,2);l(17,11,20,yy,d,2)
  top=8 if m=='bunny' else (5 if m not in {'giraffe','alpaca'} else 4)
  shaded(3,top,16,22-top,c)
  if m in {'frog'}:shaded(3,4,7,10,c);shaded(12,4,7,10,c)
  if m in {'chick','duck'}:l(9,6,10,3,d,2)
  if m=='sheep':
   for xx,yy in [(4,6),(8,4),(12,4),(15,6)]:e(xx,yy,5,5,WHITE)
  if m in {'cat','tiger'}:
   b(10,7,2,3,d);b(6,8,2,2,d);b(14,8,2,2,d)
   if m=='tiger':b(4,12,2,1,d);b(16,12,2,1,d)
  if m in {'spots','giraffe','cow'}:
   for xx,yy in ([(5,8),(13,7),(5,14),(16,14)] if m!='cow' else [(5,7),(14,8),(15,10)]):e(xx,yy,3,3,d)
  if m in {'panda','mask','wolf','red','owl'}:
   col=d if m!='red' else CREAM
   e(5,9,6,5,col);e(11,9,6,5,col)
  if m=='penguin':e(6,8,10,11,WHITE)
  if m in {'fox','dog','cat','otter','hamster','monkey','wolf','rabbit','bear','koala','lion','red','polar'}:e(6,13,10,6,CREAM)
  if m=='hamster':e(4,13,6,5,'f5ce9a');e(12,13,6,5,'f5ce9a')
  if m=='squirrel':e(6,12,10,6,CREAM);b(4,10,1,2,d);b(16,10,1,2,d)
  if m=='turtle':e(4,10,14,10,'acbf88');b(13,17,4,1,d)
  if m=='octopus':
   for xx in (3,7,12,16):e(xx,16,4,6,c)
   b(5,10,1,1,WHITE);b(16,10,1,1,WHITE)
  eyeY=11
  if m in {'frog'}:eyeY=8
  if m in {'corgi','dog'}:b(10,7,2,6,CREAM)
  if m in {'hippo','pig','capy','cow'}:
   shaded(6,13,10,6,PINK if m in {'pig','hippo'} else CREAM,d);b(8,15,1,1,d);b(13,15,1,1,d)
  elif m=='elephant':l(10,13,10,20,d,3);l(11,20,14,20,d,2)
  elif m in {'penguin','owl','duck','chick'}:poly([(8,13),(14,13),(14,15),(11,17),(8,15)],'d9964e')
  else:b(10,14,2,1,INK);b(10,15,1,1,d)
  eyeCol=WHITE if m=='panda' else INK
  if mode=='closed':b(7,eyeY+1,3,1,eyeCol);b(13,eyeY+1,3,1,eyeCol)
  elif mode!='profile':b(7,eyeY,2,3 if mode=='wide' else 2,eyeCol);b(13,eyeY,2,3 if mode=='wide' else 2,eyeCol)
  return
 forms={
 'A':[(5,5),(9,5),(11,6),(13,5),(17,5),(20,8),(20,14),(17,20),(13,21),(11,20),(7,21),(3,18),(2,11),(3,7)],
 'B':[(4,5),(17,5),(20,7),(20,19),(18,21),(4,21),(2,19),(2,8)],
 'P':[(9,4),(13,4),(16,8),(16,11),(20,15),(19,19),(16,21),(6,21),(3,19),(2,15),(6,11),(7,7)],
 'C':[(2,7),(5,6),(7,12),(10,13),(15,13),(18,10),(19,6),(22,8),(21,15),(16,20),(9,21),(4,18),(1,13)],
 'S':[(6,6),(16,6),(20,9),(21,15),(18,20),(5,20),(2,17),(1,12),(3,8)],
 'L':[(1,13),(4,11),(5,7),(9,5),(16,6),(18,9),(21,9),(21,12),(18,13),(16,18),(10,20),(6,18),(4,15),(1,15)],
 'T':[(3,6),(18,6),(21,9),(19,14),(15,18),(13,21),(8,21),(5,18),(2,13),(1,9)],
 'W':[(1,16),(7,7),(11,5),(15,7),(21,16),(18,19),(14,21),(7,21),(3,19)],
 'R':[(7,5),(15,5),(18,8),(18,18),(15,21),(7,21),(4,18),(4,8)],
 'D':[(4,6),(13,5),(19,7),(21,11),(19,17),(16,20),(8,21),(4,18),(1,14),(2,9)],
 'Q':[(4,9),(9,9),(11,11),(13,9),(18,9),(21,13),(20,18),(18,21),(13,21),(10,19),(8,21),(4,20),(1,17),(1,13)],
 'J':[(3,19),(3,16),(10,8),(15,5),(19,5),(21,7),(20,11),(12,19),(7,22),(4,22)],
 'G':[(1,17),(4,11),(8,7),(14,7),(19,11),(22,17),(19,20),(4,20)],
 'U':[(2,7),(20,7),(19,16),(16,21),(6,21),(3,17)],
 'V':[(10,3),(12,3),(21,18),(19,21),(3,21),(1,18)],
 'K':[(3,8),(6,4),(16,4),(19,8),(19,12),(16,14),(12,22),(10,22),(6,14),(3,12)]}
 if shape=='E':shaded(2,5,18,16,c)
 else:
  pts=forms[shape];poly(pts,INK)
  poly([(round(11+(a-11)*.88),round(13+(bb-13)*.86)) for a,bb in pts],c)
 if cat=='水果':
  if m in {'apple','greenapple','pear','asianpear','orange','tangerine','lemon','lime','grapefruit','peach','plum','pomegranate','persimmon','avocado','fig','mango','lychee','longan'}:
   l(10,7,11,3,d);poly([(11,5),(14,2),(18,2),(16,5),(12,6)],LEAF)
  if m in {'apple','greenapple','pear','asianpear','orange','tangerine','lemon','lime','grapefruit','peach','plum','mango'}:b(5,10,2,1,CREAM)
  if m in {'orange','tangerine','grapefruit','asianpear','lychee','longan','strawberry','dragon','pineapple','kiwi','fig'}:
   for a,bb in [(5,9),(15,9),(4,13),(7,16),(14,16),(17,13),(10,19)]:b(a,bb,1,1,d)
  if m in {'strawberry','pineapple','persimmon'}:poly([(5,7),(5,4),(8,5),(10,1),(12,4),(16,2),(17,5),(19,5),(17,8),(12,7),(8,9)],LEAF)
  if m in {'raspberry','blackberry','grapes','muscat'}:
   for ii,(a,bb) in enumerate([(3,5),(8,4),(13,5),(4,10),(13,10),(7,14),(11,14),(8,17)]):shaded(a,bb,6,6,c,d)
   l(10,6,12,2,LEAF,2);b(13,2,3,2,LEAF2)
  if m=='blueberry':b(7,6,7,3,d);b(10,5,2,1,INK)
  if m=='banana':l(4,8,5,13,CREAM);b(3,6,2,2,d);b(19,6,2,2,d)
  if m in {'watermelon','cantaloupe'}:
   l(3,16,7,19,d,2);l(7,19,14,19,d,2);l(14,19,19,16,d,2)
   for a,bb in [(7,12),(13,10),(6,15),(15,15),(10,16)]:b(a,bb,1,1,INK)
  if m=='cherry':
   l(6,10,11,3,LEAF);l(16,10,11,3,LEAF);e(4,11,3,2,CREAM);e(15,11,3,2,CREAM)
  if m=='kiwi':e(4,7,14,12,LEAF2);e(7,9,8,8,CREAM);b(6,11,1,1,d);b(15,11,1,1,d);b(9,17,1,1,d)
  if m=='dragon':
   for a,bb in [(3,9),(16,7),(17,13),(6,17)]:poly([(a,bb),(a+3,bb-2),(a+3,bb+1),(a+1,bb+2)],LEAF)
  if m=='pomegranate':poly([(7,7),(7,3),(9,4),(11,2),(13,4),(15,3),(15,7)],d)
  if m=='coconut':e(4,7,14,10,WHITE);b(7,18,7,1,d);b(15,18,2,1,d)
  if m=='avocado':e(5,9,12,10,CREAM);e(8,13,6,6,'a37462')
  if m=='fig':e(6,10,10,9,'e3b2c1')
 else:
  if m in {'toast','cake','mooncake','milk','juice','chocolate','burger','sushi'}:
   b(4,7,14,2,d);b(5,8,12,1,CREAM)
  if m=='croissant':
   for a,bb in [(5,12),(8,15),(13,15),(17,12)]:l(a,bb,a+1,bb+4,d)
  if m=='baguette':
   for a,bb in [(8,15),(11,12),(14,9)]:l(a,bb,a+2,bb+1,CREAM)
  if m in {'bao','dumpling','shumai'}:
   for a in (7,10,13,16):l(a,8,11,12,d)
   if m=='shumai':e(5,5,12,5,CREAM);b(10,6,3,2,'c77f59')
  if m=='onigiri':b(7,15,8,6,d);b(9,16,4,2,'6d8180')
  if m=='sushi':b(3,14,16,4,d);b(4,7,14,4,'e79a88');b(5,8,12,1,CREAM)
  if m=='purple':
   for a,bb in [(5,9),(8,7),(15,10),(5,16),(14,17)]:b(a,bb,2,1,d)
  if m in {'noodles','friedrice','hotpot','pudding','boba','cupcake'}:
   b(3,8,16,2,d)
   if m=='noodles':e(4,6,14,4,CREAM);l(12,8,18,2,d);l(15,8,21,3,d)
   if m=='hotpot':b(1,10,3,3,d);b(18,10,3,3,d);b(7,5,2,3,CREAM);b(13,4,2,3,CREAM)
   if m=='friedrice':e(4,5,14,5,CREAM);b(7,7,2,1,LEAF);b(13,7,2,1,'d38b59')
   if m=='pudding':e(3,6,16,4,d);b(6,7,10,1,'c79260')
   if m=='boba':l(13,8,15,2,d,2);b(7,17,2,2,d);b(11,18,2,2,d);b(15,16,2,2,d)
   if m=='cupcake':e(3,4,16,9,c);b(10,2,3,3,'ce7186');b(6,6,3,1,CREAM)
  if m in {'pizza','sandwich','taco'}:
   col='cd8074' if m=='pizza' else LEAF
   for a,bb in [(9,8),(12,10),(6,14),(14,16)]:e(a,bb,3,3,col)
   b(5,18,12,1,d)
  if m=='burger':b(3,12,16,2,LEAF);b(3,14,16,2,'9f6c64');b(4,17,14,1,CREAM);b(6,9,2,1,CREAM);b(13,9,2,1,CREAM)
  if m=='fries':
   for a,bb in [(5,6),(8,2),(11,4),(14,3),(17,6)]:b(a,bb,2,10,c)
   poly([(3,10),(19,10),(17,21),(5,21)],d);b(6,13,10,1,'e19b89')
  if m=='egg':e(6,9,10,9,'ecc16f');b(8,11,3,2,CREAM)
  if m=='omelet':l(5,8,17,9,'bd7367');l(6,10,16,11,'bd7367')
  if m in {'milk','juice'}:poly([(3,7),(6,3),(15,3),(19,7)],c);b(6,3,9,1,d);b(3,12,16,2,d);b(5,18,12,1,CREAM)
  if m=='cake':b(4,12,14,2,'e7a1a7');e(9,4,5,4,'dc8792');b(11,3,2,1,LEAF)
  if m=='donut':
   e(6,6,10,10,'eebfce');e(9,8,4,4,d);b(5,9,1,1,CREAM);b(16,10,1,1,CREAM);b(7,16,1,1,CREAM)
  if m=='icecream':e(3,3,16,12,c);b(6,7,4,1,CREAM);l(8,16,12,20,d);l(13,16,11,19,d)
  if m=='popsicle':b(10,20,3,3,d);b(7,8,2,9,CREAM)
  if m=='cookie':
   for a,bb in [(5,10),(9,7),(14,9),(15,15),(6,15),(10,18)]:e(a,bb,3,2,d)
  if m=='mooncake':b(5,9,12,1,'f2ce96');b(5,16,12,1,d);b(6,11,1,4,d);b(15,11,1,4,d)
  if m=='mochi':e(5,8,12,10,'edcce2');b(7,9,4,1,WHITE)
  if m=='chocolate':b(9,8,1,11,d);b(14,8,1,11,d);b(4,12,14,1,d);b(4,17,14,1,d)
 _extension['extra_produce'](m,b,e,poly,l,INK,c,d,LEAF,CREAM)
 ey=14 if m in {'banana','donut','boba','cupcake','shumai'} else 12
 if mode=='closed':b(7,ey+1,3,1,INK);b(13,ey+1,3,1,INK)
 elif mode!='profile':b(8,ey,1 if mode!='wide' else 2,2,INK);b(14,ey,1 if mode!='wide' else 2,2,INK)
 if mode!='profile':b(10,ey+3,3,1,INK)


def render_profile(p,i):
 R=Raster()
 _,_,cat,color,dark,shape,mark=p
 b,e,l=R.b,R.e,R.line
 dy=(0,0,1,0)[i]
 def arm(x,y,a,z,shade):
  l(x,y,a,z,INK,3);l(x,y,a,z,shade,2)
  b(a,z,3,2,color)
 # Keep the old card anchor; both feet and the keyboard stay fixed while the shoulders lean.
 b(28,30,14,3,INK);b(29,29,12,2,'88a2a7')
 for k in (30,33,36,39):b(k,29,1,1,'e7ecdc')
 e(18,26,11,4,INK);b(25,28,3,5,INK);b(25,32,6,2,dark)
 arm(19+dy,22,33,25+i%2*2,dark)
 if mark in {'cat','squirrel','monkey','fox','red','mask','tiger','wolf','otter'}:
  l(14,27,8,27,INK,3);l(8,27,5,24,INK,3);b(6,22,2,5,INK);l(7,25,11,28,dark)
 elif cat=='动物':
  b(11,24,2,7,INK)
 b(13,23,9,8,INK);b(14,24,7,6,dark if cat=='人物' else color);b(14,27,7,2,dark)
 b(15,19,8+dy,7,INK);b(16,20,6+dy,5,dark if cat=='人物' else color)
 b(17,29,9,3,INK);b(23,30,4,5,INK);b(24,33,7,2,INK);b(24,33,5,1,color)
 # Retain the role's species/food silhouette and decorations from the original pixel drawing.
 # Squash the marked facing plane and add a projecting right profile, not a second frontal eye.
 raw=Raster()
 petmark(raw,0,0,p,'profile')
 hx,hy=11+dy,5
 for yy in range(23):
  for xx in range(15):
   sx=xx*22//15
   px=raw.rows[yy][sx*4:sx*4+4]
   if px[3]:b(hx+xx,hy+yy,1,1,px[:3].hex())
 if cat=='动物':
  if mark in {'duck','chick','owl','penguin'}:
   b(hx+13,hy+13,6,3,INK);b(hx+14,hy+13,4,2,'d9964e')
  elif mark=='elephant':
   l(hx+14,hy+13,hx+18,hy+17,INK,3);l(hx+15,hy+14,hx+18,hy+17,color,2)
  else:
   b(hx+13,hy+13,5,4,INK);b(hx+13,hy+13,4,3,CREAM if mark in {'fox','dog','cat','otter','wolf','lion','panda','koala'} else color)
   b(hx+16,hy+13,2,1,dark)
  eye_y=8 if mark=='frog' else 11
  eye_col=WHITE if mark=='panda' else INK
  b(hx+11,hy+eye_y,1,2,eye_col)
 else:
  eye_y=14 if mark in {'banana','donut','boba','cupcake','shumai'} else 12
  # One dark eye and a short flat mouth on the facing side.
  b(hx+11,hy+eye_y,1,2,INK);b(hx+12,hy+eye_y+3,2,1,INK)
 arm(19+dy,23,28+i%2,27-i%2*2,color)
 return R


from runpy import run_path
_unread=run_path(str(SCRIPT/'completed_unread.py'))
DEMO_FRAMES=json.loads((SCRIPT/'running-profile-demo.json').read_text())
def approved_frame(id,i):
 out=Raster()
 for x,y,w,h,color in DEMO_FRAMES[id][i]:
  out.b(x,y,w,h,color)
 return out

def render(p,s,i):
 if s=='running':
  return approved_frame(p[0],i) if p[0] in DEMO_FRAMES else render_profile(p,i)
 R=Raster(); _,_,cat,c,d,shape,m=p
 b,e,l=R.b,R.e,R.line
 body=c if cat=='动物' else d
 skin=c
 if m in {'panda','penguin','cow'}:body=d
 def foot(x,y):
  e(x,y,7,5,INK);e(x+1,y+1,5,3,skin)
 def face(x,y,mode='normal'):petmark(R,x,y,p,mode)
 def paw(a,v,x,y,raised=False):
  l(x,y,a,v,INK,3);l(x+1,y+1,a+1,v+1,body)
  e(a-1,v-1,6,5,INK);e(a,v,4,3,skin)
  if raised:b(a+1,v+1,2,1,CREAM)
 def badge(k):
  sym={'wait':['00100','00100','00100','00000','00100'],'fail':['10001','01010','00100','01010','10001'],'unknown':['01110','00010','00110','00000','00100']}[k]
  b(31,3,11,9,INK);b(32,4,9,7,{'wait':'ebc781','fail':'ec9ca6','unknown':'b9c7d5'}[k]);b(32,11,2,2,{'wait':'ebc781','fail':'ec9ca6','unknown':'b9c7d5'}[k])
  for yy,row in enumerate(sym):
   for xx,v in enumerate(row):
    if v=='1':b(34+xx,5+yy,1,1,INK)
 if s=='stopped' and i:
  if i==1:
   e(6,21,24,13,INK);e(7,22,22,11,body);foot(8,29);face(16,10)
  else:
   b(28,29,14,5,'65788d');b(29,28,12,4,'a2b5c5');b(30,29,10,1,'bdcad3')
   e(3,24,28,10,INK);e(4,25,25,8,body);e(5,29,9,4,skin);foot(15,29);face(19,12,'closed')
  return R
 dx=({'planning':[0,0,1,0],'running':[1,2,1,2],'waiting':[0,0,0,0],'completed':[0,1,1,0,0],'failed':[1,-2,-1,-1],'stopped':[0,0,0,0],'unknown':[0,0,1,1]}[s])[i]
 dy=({'planning':[1,2,2,1],'running':[0,1,0,1],'waiting':[0,0,0,0],'completed':[1,0,-1,0,0],'failed':[0,-2,-1,-1],'stopped':[0,0,0,0],'unknown':[0,1,2,2]}[s])[i]
 x=4+dx; y=4+dy
 if m in {'cat','squirrel','monkey','fox','red','raccoon','mask','tiger','wolf'}:
  l(6,30,2,28,INK,3);l(2,28,2,24,INK,3);l(3,28,3,24,c);b(4,30,4,1,c)
 e(x+2,21,18,13,INK);e(x+3,22,16,11,body);e(x+6,24,10,8,body if cat=='人物' else skin)
 foot(x+2,29);foot(x+13,29);face(x+(1 if s=='unknown' and i>=2 else 0),y,'wide' if s=='failed' and i else 'normal')
 sx=x+15;sy=26
 if s=='planning':
  b(28,29,11,5,INK);b(29,28,9,5,CREAM);b(30,29,6,1,'ad9b7f');b(31,31,5,1,'ad9b7f')
  if i<3:
   paw(28+i,26-i%2,sx,sy);l(33+i,25,31+i,30,'ac6f56')
  else:paw(22,23,sx,sy)
 elif s=='waiting':
  paw(26,27-min(i,2)*7,sx,sy,True)
  if i>=2:badge('wait')
 elif s=='completed':
  def book(x,y,c,d):
   b(x,y,11,4,INK);b(x+1,y,10,1,c);b(x+1,y+1,2,2,c);b(x+3,y+1,7,2,CREAM);b(x+1,y+3,10,1,d)
  book(31,30,'79a89a','42685f');book(31,26,'d4a275','865d54')
  bx,by=[(27,15),(29,18),(31,21),(31,22),(31,22)][i]
  paw(bx-4,by+1,sx,sy) if i<4 else paw(x+15,29,sx,sy)
  book(bx,by,'92a9cf','566e93')
 elif s=='failed':
  paw(29 if i==0 else x+17,29 if i==0 else 24,sx,sy)
  if i:badge('fail')
 elif s=='unknown':
  paw(x+16,29,sx,sy)
  if i>=2:badge('unknown')
 else:paw(x+16,29,sx,sy)
 return R
def chunk(k,v):return struct.pack("!I",len(v))+k+v+struct.pack("!I",zlib.crc32(k+v))
def png(w,h,rows):
 assert len(rows)==h and all(len(r)==w*4 for r in rows)
 return b'\x89PNG\r\n\x1a\n'+chunk(b'IHDR',struct.pack("!IIBBBBB",w,h,8,6,0,0,0))+chunk(b'IDAT',zlib.compress(b''.join(b'\0'+r for r in rows),9))+chunk(b'IEND',b'')
def uri(b):return 'data:image/png;base64,'+base64.b64encode(b).decode()
trial=[approved_frame('office-person',i).rows for i in range(4)]
(ROOT/'OfficeTrial-running.png').write_bytes(png(W*4,H,[b''.join(l[y] for l in trial) for y in range(H)]))
aliases=json.loads((SCRIPT/'star-puns.json').read_text())
preview=[]; files={}; thumbs=[]; covers=set(); counts=collections.Counter()
for idx,p in enumerate(spec,1):
 key,name,cat,*_=p
 counts[cat]+=1
 man={"schemaVersion":1,"id":key,"displayName":name,"category":cat,"frameSize":{"width":W,"height":H},"anchor":{"x":16,"y":34},"layout":"horizontal","states":{}}
 prev={"id":key,"name":name,"cat":cat,"n":idx,"states":[]}
 if key in aliases:
  man["aliases"]=aliases[key]
  prev["aliases"]=aliases[key]
 per_phase={}
 for state,label,ms in states:
  frames=[render(p,state,i).rows for i in range(len(ms))]
  assert len({hashlib.sha256(b''.join(f)).digest() for f in frames})>1,(key,state)
  for f in frames:
   assert all(f[y][x*4+3]==0 for x,y in ((0,0),(W-1,0),(0,H-1),(W-1,H-1)))
  sheet=png(W*len(ms),H,[b''.join(f[y] for f in frames) for y in range(H)])
  assert struct.unpack("!II",sheet[16:24])==(W*len(ms),H)
  per_phase[state]=frames
  files['characters/'+key+'/'+state+'.png']=sheet
  item={"sheet":state+".png","frameCount":len(ms),"durationsMs":ms,"holdFrame":len(ms)-1,"loop":state=='running'}
  man["states"][state]=item
  prev["states"].append({**item,"label":label,"image":uri(sheet)})
  if state=='planning':
   thumb=png(W,H,frames[-1]);covers.add(hashlib.sha256(thumb).digest());thumbs.append(frames[-1]);prev["thumb"]=uri(thumb)
 v=_unread['variant']()
 vf=_unread['compose'](per_phase["waiting"],per_phase["completed"],key,p[3],len(per_phase["waiting"])-1,len(per_phase["completed"])-1)
 v_sheet=_unread['encode'](vf)
 files['characters/'+key+'/'+v['sheet']]=v_sheet
 man["variants"]={"completedUnread":v}
 prev["states"].append({**v,"label":"已完成 · 未读","image":uri(v_sheet)})
 files['characters/'+key+'/manifest.json']=(json.dumps(man,ensure_ascii=False,indent=2)+'\n').encode()
 preview.append(prev)
number=len(spec)
assert len(covers)==number and sum(k.endswith('.png') for k in files)==number*(len(states)+1)
html=(SCRIPT/'template.html').read_text().replace('__PAYLOAD__',json.dumps(preview,ensure_ascii=False,separators=(',',':')),1)
html=html.replace('__COUNT__',str(number)).replace('__SUMMARY__',' · '.join(str(counts[k])+' 个'+k for k in ('动物','水果','食物','人物')))
(ROOT/'preview.html').write_text(html)
readme=f"""# BuddyDesk · {number} 个像素角色
{counts["动物"]} 个动物、{counts["水果"]} 个水果、{counts["食物"]} 个食物、{counts["人物"]} 个新增人物。办公小人作为独立原始角色另计。全部统一七态动作，包含完成未读变体；人名梗采用原创服饰、道具和像素造型，不摹绘真人肖像。
- 双击预览 HTML 可按类别浏览，也支持按中文名和英文 ID 搜索。点选一个角色查看七种动作。
- characters 下每个目录包含 7 张 RGBA 透明 PNG 横排帧图及 manifest.json。素材使用 44×38 像素单帧，以 0 起算，水平裁帧，不使用插值。屏幕上优先整数倍放大。
- durationsMs 为逐帧时长，holdFrame 为静止和减弱动态效果时使用的帧，loop 只在 running 为 true。
- 规划写便签、运行朝右侧身敲键盘、待处理抬手、完成叠书、失败后缩、停止躺下、未知歪头。
- catalog.json 是角色总索引。预览不依赖网络。正式应用应仅在卡片可见且窗口活跃时循环，历史任务直接定格。
"""
files['README.md']=readme.encode()
files['catalog.json']=(json.dumps([{"id":p['id'],"displayName":p['name'],"category":p['cat'],"manifest":"characters/"+p['id']+"/manifest.json",**({"aliases":p["aliases"]} if "aliases" in p else {})} for p in preview],ensure_ascii=False,indent=2)+'\n').encode()
with zipfile.ZipFile(ROOT/'PixelCharacters.zip','w',zipfile.ZIP_DEFLATED) as z:
 for k,v in files.items():z.writestr(k,v)
 z.writestr('preview.html',html)
with zipfile.ZipFile(ROOT/'PixelCharacters.zip') as z:
 assert z.testzip() is None and len(z.namelist())==number*(len(states)+2)+3
 assert len([k for k in z.namelist() if k.endswith('manifest.json')])==number
contact=[]; bg=bytes.fromhex('faf7efff')
for base in range(0,number,10):
 for y in range(H):
  row=b''
  for thumb in thumbs[base:base+10]:
   for x in range(0,W*4,4):
    px=thumb[y][x:x+4];row+=bytes(px if px[3] else bg)*2
   row+=bg*4
  row+=bg*((10-len(thumbs[base:base+10]))*(W*2+4))
  contact.extend([row,row])
(ROOT/'qa.png').write_bytes(png((W*2+4)*10,len(contact),contact))
print("PASS",dict(counts),len(covers),"unique thumbnails,", number*len(states), "sheets,", number, "manifests")
