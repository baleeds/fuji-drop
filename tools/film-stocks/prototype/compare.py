import numpy as np, glob, sys
from PIL import Image, ImageDraw
from scipy.interpolate import RegularGridInterpolator
sys.path.insert(0,'.')
import looks as L, new
def read_cube(path):
    n=None; vals=[]
    for line in open(path):
        t=line.split()
        if not t or t[0].startswith('#'): continue
        if t[0]=='LUT_3D_SIZE': n=int(t[1]); continue
        try: vals.append([float(x) for x in t[:3]])
        except ValueError: pass
    a=np.array(vals).reshape(n,n,n,3)  # [b][g][r]
    g=np.linspace(0,1,n)
    return RegularGridInterpolator((g,g,g),a)
def apply_cube(img,f):
    flat=img.reshape(-1,3)[:,::-1]  # (b,g,r)
    return np.clip(f(np.clip(flat,0,1)).reshape(img.shape),0,1)
def load(p,w=420):
    im=Image.open(p).convert('RGB'); s=w/im.width
    return np.asarray(im.resize((w,int(im.height*s)))).astype(float)/255
cube=lambda name: read_cube(glob.glob(f'luts/{name}/*.cube')[0])
import new as N
hand={'portra':N.L.LOOKS['PastelNeg (Portra)'],'gold':N.L.LOOKS['Golden (Gold)'],'kodachrome':N.L.LOOKS['RetroSlide (Kodachrome)']}
rows=[('portra','kodak_portra_400'),('gold','kodak_gold_200'),('kodachrome','kodak_kodachrome_64')]
for imgpath,out in [(sys.argv[1],'cmp_land.png'),('chart.png','cmp_chart.png')]:
    img=load(imgpath); h,w=img.shape[:2]
    cols=['original','hand-tuned (ours)','spektrafilm, +4 (default)','spektrafilm, +2.5']
    sheet=Image.new('RGB',(4*w,len(rows)*(h+18)),'black'); d=ImageDraw.Draw(sheet)
    for r,(k,stock) in enumerate(rows):
        tiles=[img, L.apply(img,hand[k]), apply_cube(img,cube(f'{stock}_s4')), apply_cube(img,cube(f'{stock}_s2.5'))]
        for c,t in enumerate(tiles):
            x,y=c*w,r*(h+18); sheet.paste(Image.fromarray((t*255+.5).astype(np.uint8)),(x,y+18))
            d.text((x+4,y+3),f'{stock.replace("kodak_","")} · {cols[c]}' if c else cols[c],fill='white')
    sheet.save(out)
