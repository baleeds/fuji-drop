import numpy as np, sys
from PIL import Image, ImageDraw

def smooth(a,b,x):
    t=np.clip((x-a)/(b-a),0,1); return t*t*(3-2*t)

def contrast(x,c):
    s=x*x*(3-2*x); return x+c*(s-x)

def hsv(rgb):
    r,g,b=rgb[...,0],rgb[...,1],rgb[...,2]
    mx=rgb.max(-1); mn=rgb.min(-1); d=mx-mn
    h=np.zeros_like(mx)
    m=d>1e-6
    rc=np.where(m,(mx-r)/np.where(m,d,1),0); gc=np.where(m,(mx-g)/np.where(m,d,1),0); bc=np.where(m,(mx-b)/np.where(m,d,1),0)
    h=np.where(r==mx,bc-gc,np.where(g==mx,2+rc-bc,4+gc-rc))
    h=np.where(m,(h/6)%1,0)
    s=np.where(mx>1e-6,d/np.where(mx>1e-6,mx,1),0)
    return h,s,mx
def rgb_(h,s,v):
    i=np.floor(h*6); f=h*6-i; p=v*(1-s); q=v*(1-s*f); t=v*(1-s*(1-f)); i=i.astype(int)%6
    out=np.stack([np.choose(i,[v,q,p,p,t,v]),np.choose(i,[t,v,v,q,p,p]),np.choose(i,[p,p,t,v,v,q])],-1)
    return out

W=np.array([0.2126,0.7152,0.0722])
def apply(rgb,R):
    x=rgb.copy()
    if R.get('mono'):
        w=np.array(R['mono']); y=(x*w).sum(-1,keepdims=True)/w.sum(); x=np.repeat(y,3,-1)
    else:
        h,s,v=hsv(x)
        dh=np.zeros_like(h); ks=np.ones_like(h); kv=np.ones_like(h)
        for (c,wid,shift,sat,val) in R.get('bands',[]):
            d=np.abs(((h*360-c+180)%360)-180)
            wgt=np.where(d<wid,0.5+0.5*np.cos(np.pi*d/wid),0)*smooth(0.0,0.25,s)
            dh+=wgt*shift/360; ks*=1+wgt*(sat-1); kv*=1+wgt*(val-1)
        x=rgb_((h+dh)%1,np.clip(s*ks,0,1),np.clip(v*kv,0,1))
        y=(x*W).sum(-1,keepdims=True)
        x=y+(x-y)*R.get('sat',1)
        x=np.clip(x,0,1)
    x=contrast(x,R.get('contrast',0))
    if 'curve' in R:
        x=np.interp(x,*zip(*R['curve']))
    y=(x*W).sum(-1,keepdims=True)
    sh=(1-smooth(0.0,0.55,y)); hi=smooth(0.45,1,y)
    x=x+sh*np.array(R.get('shadow',(0,0,0)))+hi*np.array(R.get('highlight',(0,0,0)))
    b,wp=R.get('black',0),R.get('white',1)
    x=b+(wp-b)*x
    return np.clip(x,0,1)

LOOKS={
 'Chrome':dict(sat=0.78,contrast=0.32,shadow=(-0.012,0.0,0.012),highlight=(0.012,0.006,-0.01),
   bands=[(210,45,-4,1.18,0.88),(120,60,-12,0.7,0.95),(55,30,-4,0.8,1.0),(0,30,4,0.85,0.97)]),
 'Slide':dict(sat=1.22,contrast=0.45,black=0.0,
   bands=[(220,45,-6,1.15,0.86),(115,55,8,1.15,0.92),(0,30,-3,1.08,0.95),(30,25,0,0.9,1.03)]),
 'Studio':dict(sat=1.06,contrast=0.1,highlight=(0.01,0.005,0),
   bands=[(25,25,2,0.88,1.05),(210,40,-4,1.1,1.0),(120,50,0,1.0,1.0)]),
 'Portrait':dict(sat=0.86,contrast=-0.08,black=0.02,shadow=(-0.005,0.006,0.004),
   bands=[(25,28,3,0.85,1.05),(120,55,-6,0.85,1.0)]),
 'Negative':dict(sat=0.8,contrast=0.12,black=0.03,white=0.97,
   curve=[(0,0),(0.25,0.22),(0.6,0.62),(0.85,0.92),(1,1)],
   shadow=(-0.03,0.0,0.015),highlight=(0.03,0.0,-0.02),
   bands=[(0,30,10,0.95,0.95),(25,25,6,0.85,1.0),(120,55,-20,0.8,0.92),(210,40,-10,0.85,0.95)]),
 'Cine':dict(sat=0.62,contrast=-0.22,black=0.035,white=0.96,shadow=(-0.02,0.008,0.02),highlight=(0.012,0.006,-0.006),
   bands=[(120,55,-6,0.85,1.0),(210,45,-8,0.9,1.0)]),
 'Bleach':dict(sat=0.35,contrast=0.65,black=0.01,shadow=(-0.006,0,0.006)),
 'Mono':dict(mono=(0.35,0.5,0.15),contrast=0.25,black=0.0),
 'Mono+R':dict(mono=(0.62,0.38,0.0),contrast=0.4),
 'Sepia':dict(mono=(0.3,0.55,0.15),contrast=0.15,black=0.02,shadow=(0.02,0.0,-0.02),highlight=(0.03,0.01,-0.03)),
}
if __name__=='__main__':
    img=np.asarray(Image.open(sys.argv[1]).convert('RGB')).astype(float)/255
    s=360/max(img.shape[:2]); im=Image.fromarray((img*255).astype(np.uint8)).resize((int(img.shape[1]*s),int(img.shape[0]*s)))
    img=np.asarray(im).astype(float)/255
    tiles=[('Original',img)]+[(k,apply(img,v)) for k,v in LOOKS.items()]
    h,w=img.shape[:2]; cols=4; rows=(len(tiles)+cols-1)//cols
    sheet=Image.new('RGB',(cols*w,rows*(h+20)),'black'); d=ImageDraw.Draw(sheet)
    for i,(n,t) in enumerate(tiles):
        x,y=(i%cols)*w,(i//cols)*(h+20); sheet.paste(Image.fromarray((t*255+0.5).astype(np.uint8)),(x,y+20)); d.text((x+4,y+4),n,fill='white')
    sheet.save(sys.argv[2])
