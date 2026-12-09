# Original pixel headwear/motifs for BuddyDesk. Coordinates are shared by all poses.
def human_mark(R,x,y,p,mode,ink,cream):
 key,name,cat,skin,dark,hat,code=p
 i=int(code[1:]); hair=("383044","5b3d38","404859","895247","574537")[i%5]
 accent=("eac36e","83d6c6","f2a4ac","96b9f0","b4db87","ceadf4","f3b188")[i%7]
 def b(a,z,w,h,c): R.b(x+a,y+z,w,h,c)
 def e(a,z,w,h,c): R.e(x+a,y+z,w,h,c)
 def poly(pts,c): R.p([(x+a,y+z) for a,z in pts],c)
 def line(a,z,u,v,c,w=1): R.line(x+a,y+z,x+u,y+v,c,w)
 e(3,6,17,16,ink); e(4,7,15,14,skin)
 e(2,12,4,5,ink); e(16,12,4,5,ink);b(3,13,2,2,skin);b(17,13,2,2,skin)
 poly([(4,12),(4,8),(6,5),(15,5),(18,8),(18,11),(15,10),(13,11),(11,9),(8,10),(6,12)],hair)
 if hat=="scholar":
  b(5,4,12,5,ink);b(6,4,10,3,dark);b(2,7,18,2,ink);b(5,6,12,1,accent)
 elif hat=="bun":
  e(7,0,8,8,ink);e(8,1,6,5,hair);b(7,5,8,1,accent)
 elif hat=="beret":
  e(2,3,17,7,ink);e(3,3,14,5,dark);b(11,2,2,2,accent)
 elif hat=="quiff":
  poly([(5,10),(4,7),(6,6),(5,2),(11,4),(14,1),(15,4),(18,3),(19,5),(18,9),(12,8),(9,10)],hair)
  line(6,6,10,7,accent)
 elif hat=="helmet":
  e(2,1,18,14,ink);e(3,2,16,11,dark);b(3,9,16,2,accent)
 elif hat=="top":
  b(6,1,11,7,ink);b(7,2,9,5,dark);b(7,6,9,1,accent);b(3,8,17,2,ink)
 elif hat=="headband":
  b(3,8,16,3,ink);b(4,8,14,2,accent);b(10,7,3,3,cream);line(3,10,1,14,dark)
 elif hat=="beanie":
  e(3,2,17,10,ink);e(4,3,15,7,dark);b(3,8,17,2,accent);e(8,0,5,4,accent)
 elif hat=="hood":
  poly([(2,13),(2,8),(6,3),(11,1),(17,3),(20,8),(20,17),(17,19),(17,11),(15,7),(8,7),(5,10),(5,18)],ink)
  line(3,10,8,4,dark,2);line(11,3,17,7,dark,2)
 elif hat=="crown":
  poly([(4,9),(3,3),(7,5),(11,1),(14,5),(19,3),(18,9)],ink)
  poly([(5,8),(5,5),(8,6),(11,3),(14,6),(17,5),(17,8)],accent)
 elif hat=="cap":
  e(4,2,16,10,ink);e(5,3,14,7,dark);b(9,8,12,2,ink);b(12,8,7,1,accent)
 elif hat=="bow":
  poly([(3,7),(2,3),(6,3),(9,5),(12,3),(16,3),(16,7),(12,8),(9,6),(6,8)],ink)
  b(4,4,4,2,accent);b(11,4,4,2,accent);b(8,5,3,2,cream)
 elif hat=="visor":
  b(5,4,12,5,ink);b(6,5,10,3,accent);b(5,8,16,2,dark)
 elif hat=="earmuff":
  e(2,4,18,12,ink);e(4,6,14,11,skin);b(2,10,4,6,dark);b(16,10,4,6,dark);b(3,11,1,3,accent);b(18,11,1,3,accent)
 elif hat=="round":
  e(4,3,15,11,hair);b(5,7,13,2,accent);b(7,5,3,1,cream)
 elif hat=="scarf":
  b(5,18,13,3,ink);b(6,18,11,2,accent);b(14,20,3,2,dark)
 elif hat=="goggles":
  b(5,9,13,5,ink);b(6,10,4,2,accent);b(13,10,4,2,accent)
 if mode=="closed":
  b(7,14,3,1,ink);b(13,14,3,1,ink)
 elif mode!="profile":
  b(7,12,2,3 if mode=="wide" else 2,ink);b(13,12,2,3 if mode=="wide" else 2,ink)
 if mode!="profile": b(10,16,3,1,ink)
 # Side accessory remains readable at the native 44×38 size.
 motifs=["seed","brush","book","leaf","spoon","cup","star","apple","bolt","note","duck","compass","flower","moon","key","torch","flag","ticket","gear","gem","cloud","bell","shell","pin","spark","bead","ribbon","petal","anchor","badge","dial","thread","tag","lantern","wrench"]
 if i>=17:
  star_prop(i,b,e,poly,line,ink,cream)
  return
 k=motifs[i]
 if k in {"brush","spoon","torch","flag","pin","wrench","key","anchor","thread"}:
  line(17,18,21,10,ink,1);b(19,10,3,2,accent)
  if k in {"flag","torch","wrench","key"}:b(18,10,2,2,cream)
 elif k in {"book","ticket","tag","ribbon","badge","lantern","cup"}:
  b(17,14,5,6,ink);b(18,15,3,4,accent);b(19,16,2,1,cream)
  if k in {"cup","lantern"}:b(20,12,1,3,dark)
 elif k in {"star","bolt","spark","flower","gem","compass","cloud","petal","dial","gear"}:
  poly([(19,12),(20,14),(22,15),(21,16),(21,19),(19,18),(17,19),(17,16),(16,15),(18,14)],ink)
  b(18,15,3,2,accent);b(19,14,1,4,cream)
 else:
  e(16,14,6,6,ink);e(17,15,4,4,accent);b(18+(i%2),16,1,2,cream)

def extra_produce(mark,b,e,poly,line,ink,c,d,leaf,cream):
 if mark=="yangmei":
  line(10,7,12,3,leaf,2)
  for a,z in [(5,8),(9,7),(14,8),(17,11),(4,12),(6,16),(15,16),(9,19),(13,19)]:e(a,z,2,2,d)
 elif mark=="loquat":
  poly([(9,6),(13,2),(17,2),(15,5),(11,7)],leaf);b(5,10,3,2,cream);b(9,19,4,1,d)
 elif mark=="mangosteen":
  poly([(4,7),(6,4),(9,3),(11,5),(14,3),(17,5),(19,8),(14,9),(11,7),(8,9)],leaf)
  b(10,3,2,3,d);e(7,14,8,6,cream)
 elif mark=="starfruit":
  poly([(11,2),(14,8),(21,9),(17,14),(18,21),(11,18),(4,21),(5,14),(1,9),(8,8)],ink)
  poly([(11,4),(13,9),(19,10),(16,14),(17,19),(11,17),(5,19),(6,14),(3,10),(9,9)],c)
  b(10,7,2,2,cream);b(10,17,2,1,d)
 elif mark=="zongzi":
  line(4,17,16,9,d,2);line(7,18,16,11,cream);line(10,7,14,19,cream)
 elif mark=="flowerroll":
  e(4,8,14,12,d);e(5,9,12,10,c);e(9,10,7,6,d);e(10,11,5,4,cream);b(6,17,4,1,cream)
 elif mark=="oden":
  line(9,4,14,21,d,2)
  for a,z,col in [(5,7,'e6bc86'),(6,12,'f2deac'),(9,16,'d38e69')]:
   e(a,z,10,5,ink);e(a+1,z+1,8,3,col)
 elif mark=="eggtart":
  for a in (4,7,10,13,16):line(a,11,a+1,19,d)
  e(2,6,19,8,ink);e(3,7,17,6,'f4c65f');b(6,9,5,1,cream)

# These are props for the name jokes, not portraits of the artists.
def star_prop(i,b,e,p,l,ink,white):
 if i==17: # wheel
  e(15,13,7,8,ink);e(16,14,5,6,'b8cae2');b(18,14,1,6,ink);b(16,16,5,1,ink);b(18,16,1,1,white)
 elif i==18: # soap and bubbles
  e(15,16,7,5,ink);e(16,17,5,3,'95ded3');b(18,13,2,2,white);b(21,12,1,1,'a4dfe2')
 elif i==19: # radio
  b(16,14,6,7,ink);b(17,15,4,5,'f1ad7a');l(19,15,21,11,ink);b(18,16,2,1,white);b(19,18,2,1,ink)
 elif i==20: # pomelo
  e(15,14,7,8,ink);e(16,15,5,6,'d7c55d');b(18,13,3,2,'76a362');b(17,16,2,1,white)
 elif i==21: # flower
  l(17,21,19,16,'57986f');e(15,13,7,6,ink);e(16,13,5,5,'f1a2ae');b(18,15,2,2,'ffd271')
 elif i==22: # star and pond
  e(15,17,7,4,ink);e(16,17,5,3,'7cb6e9');b(18,14,1,4,white);b(17,15,3,1,'e9ca70')
 elif i==23: # little orange dragon
  p([(15,18),(15,14),(17,12),(18,14),(20,12),(21,15),(22,15),(22,20),(18,21)],ink);b(16,15,5,4,'f2ab59');b(17,15,1,1,white);b(20,16,1,1,ink)
 elif i==24: # lotus knot
  p([(15,16),(16,13),(18,15),(20,13),(22,16),(21,19),(18,21),(16,19)],ink);b(16,16,5,2,'e99bae');b(18,15,2,4,white)
 elif i==25: # orange slice
  e(15,14,7,8,ink);e(16,15,5,6,'f2a35c');b(18,15,1,5,white);b(16,17,5,1,white)
 elif i==26: # pear with a note
  e(15,15,6,7,ink);b(17,14,2,3,'a9c972');e(16,17,4,4,'c4db7b');l(20,13,21,12,white);b(20,14,2,1,'83a761')
 elif i==27: # wing
  p([(15,16),(17,15),(19,12),(21,12),(22,14),(21,17),(18,21),(15,20)],ink);p([(16,17),(19,14),(21,13),(21,16),(18,19),(16,19)],'d7b6f5')
 elif i==28: # swallow
  p([(15,16),(17,15),(19,12),(20,15),(22,14),(21,18),(19,20),(17,19),(15,21)],ink);b(17,16,4,2,'b1d3f8');b(19,15,1,1,white)
 elif i==29: # berry
  e(15,13,7,8,ink);e(16,14,5,6,'c85a88');b(17,13,3,2,'82b170');b(17,16,1,1,white);b(19,18,1,1,white)
 elif i==30: # spoon
  l(15,21,19,16,ink,2);e(17,12,5,6,ink);e(18,13,3,4,'d4c7ad');b(18,14,1,1,white)
 elif i==31: # vegetable leaves
  p([(15,18),(15,14),(17,15),(18,12),(20,14),(22,13),(21,19),(18,22)],ink);l(16,15,18,19,'a9c97c',2);l(20,15,18,19,'6da661',2)
 elif i==32: # purple flag
  b(16,12,6,5,ink);b(17,13,4,3,'b68ae9');b(16,14,1,8,white)
 elif i==33: # ruyi ornament
  e(16,12,6,6,ink);e(17,13,4,4,'edb77c');l(15,21,19,16,ink,2);l(16,20,19,16,'f1ca9b')
 elif i==34: # bell with a heart
  p([(16,14),(18,12),(20,13),(21,17),(22,18),(22,20),(16,20),(15,18)],ink)
  e(16,14,5,5,'f3c86e');b(18,19,2,2,'dc8b7f');b(17,15,1,1,white);b(19,15,1,1,white);b(18,16,1,1,white)
