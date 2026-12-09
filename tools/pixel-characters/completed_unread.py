from pathlib import Path
import json, struct, sys, zlib
W,H=44,38
DURATIONS=[150,160,180,120]
NAME="completed-unread.png"
def chunk(k,v):return struct.pack("!I",len(v))+k+v+struct.pack("!I",zlib.crc32(k+v))
def encode(frames):
 n=len(frames)
 raw=b"".join(b"\0"+b"".join(f[y] for f in frames) for y in range(H))
 return b"\x89PNG\r\n\x1a\n"+chunk(b"IHDR",struct.pack("!IIBBBBB",W*n,H,8,6,0,0,0))+chunk(b"IDAT",zlib.compress(raw,9))+chunk(b"IEND",b"")
def decode(sheet,n):
 assert sheet.startswith(b"\x89PNG\r\n\x1a\n") and struct.unpack("!IIBBBBB",sheet[16:29])==(W*n,H,8,6,0,0,0), "expected straight RGBA PNG"
 z=[];i=8
 while i+12<=len(sheet):
  size=struct.unpack("!I",sheet[i:i+4])[0]
  key=sheet[i+4:i+8]
  if key==b"IDAT":z.append(sheet[i+8:i+8+size])
  i+=size+12
 data=zlib.decompress(b"".join(z)); pitch=W*n*4+1
 assert len(data)==pitch*H and all(data[y*pitch]==0 for y in range(H)), "expected native generator's unfiltered rows"
 return [[data[y*pitch+1+j*W*4:y*pitch+1+(j+1)*W*4] for y in range(H)] for j in range(n)]
def compose(waiting,done,role,color,w_hold,c_hold):
 human=(role=="office-person")
 outline="263738" if human else "343046"
 result=[]
 for q,source in enumerate([0,1,max(1,w_hold-1),w_hold]):
  rows=[bytearray(line) for line in waiting[source]]
  def fill(x,y,w,h,c=None):
   assert 0<=x<=W-w and 0<=y<=H-h and w>0 and h>0
   px=bytes.fromhex(c+"ff") if c else b"\0"*4
   for yy in range(y,y+h):rows[yy][x*4:(x+w)*4]=px*w
  fill(31,0,13,14)  # not the waiting exclamation badge
  if human:fill(27,24,17,6) # no keyboard for a completed result
  if q>=1:
   top=(11 if source==1 else 6) if human else (15 if source==1 else 8)
   wrist=(15 if source==1 else 10) if human else (20 if source==1 else 13)
   bottom=wrist+3; h=bottom-top
   fill(26 if human else 25,top,7,h)
   fill(27,top,4,h,outline)
   fill(26,top+3,1,3,outline)
   fill(26,bottom-1,4,2,outline)
   fill(28,top+1,2,h-2,color)
   fill(27,top+4,1,2,color)
   fill(27,bottom-1,2,1,color)
  for y in range(19,35):
   for x in range(31,44):
    px=done[c_hold][y][x*4:x*4+4]
    if px[3]:rows[y][x*4:x*4+4]=px
  # Distinct from waiting: no alert bubble; raised rectangular palm and book stack both remain.
  assert all(rows[y][x*4+3]==0 for y in range(14) for x in range(31,44))
  result.append(rows)
 assert len({b"".join(f) for f in result})>=2
 return result
def variant():
 return {"sheet":NAME,"frameCount":4,"durationsMs":DURATIONS,"holdFrame":3,"loop":False}
def augment(folder,role,color):
 path=folder/"manifest.json"
 m=json.loads(path.read_text())
 w,c=m["states"]["waiting"],m["states"]["completed"]
 waiting=decode((folder/w["sheet"]).read_bytes(),w["frameCount"])
 done=decode((folder/c["sheet"]).read_bytes(),c["frameCount"])
 rows=compose(waiting,done,role,color,w["holdFrame"],c["holdFrame"])
 (folder/NAME).write_bytes(encode(rows))
 m.setdefault("variants",{})["completedUnread"]=variant()
 path.write_text(json.dumps(m,ensure_ascii=False,indent=2)+"\n")
if __name__=="__main__":
 resource,design=map(Path,sys.argv[1:3])
 colors={}
 for raw in design.read_text().splitlines():
  row=raw.strip()
  if row and not row.startswith("#") and "|" in row:
   id,_,color,*_=row.split("|");colors[id]=color
 for role,color in colors.items():augment(resource/"PixelCharacters/characters"/role,role,color)
 augment(resource/"PixelTrial/office-person","office-person","efb483")
 assert len(colors)==143
 print("PASS completed-unread straight-palm sheets",len(colors)+1)
