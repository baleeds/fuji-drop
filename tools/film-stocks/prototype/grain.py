import numpy as np
from PIL import Image, ImageDraw, ImageFilter
src=Image.open('../../../Packages/LightsmithKit/Tests/LightsmithKitTests/Fixtures/scene-landscape.jpg').convert('RGB')
# a mid-toned area: sky/sea/horizon plus beach
crop=src.crop((int(src.width*0.35),int(src.height*0.35),int(src.width*0.60),int(src.height*0.35+src.width*0.25*2/3))).resize((600,400),Image.LANCZOS).filter(ImageFilter.GaussianBlur(0.8))
base=(np.asarray(crop).astype(float)/255)
lin=np.where(base<=0.04045,base/12.92,((base+0.055)/1.055)**2.4)
rng=np.random.default_rng(1)
def blur(a,s):
    r=int(3*s)+1; x=np.arange(-r,r+1); k=np.exp(-x*x/(2*s*s)); k/=k.sum()
    a=np.apply_along_axis(lambda v: np.convolve(v,k,'same'),0,a)
    return np.apply_along_axis(lambda v: np.convolve(v,k,'same'),1,a)
def octave(t,shape):
    h,w=shape; n=rng.random((int(h/t)+3,int(w/t)+3))
    ys=np.arange(h)/t; xs=np.arange(w)/t
    y0=ys.astype(int); x0=xs.astype(int); fy=(ys-y0)[:,None]; fx=(xs-x0)[None,:]
    up=(n[y0][:,x0]*(1-fy)*(1-fx)+n[y0+1][:,x0]*fy*(1-fx)+n[y0][:,x0+1]*(1-fy)*fx+n[y0+1][:,x0+1]*fy*fx)
    return blur(up,0.5*t)
A,B,D=0.07,0.07,0.196
def grain(lin,amount,size):
    t=1.2+2.8*size
    N=0.7*octave(t,lin.shape[:2])+0.3*octave(2.2*t,lin.shape[:2])
    S=amount*(A+B*size); k=S/D
    n=np.clip(0.5+k*(N-0.5),0,1)[...,None]
    return np.where(lin<0.5,2*lin*n,1-2*(1-lin)*(1-n))
def enc(x): x=np.clip(x,0,1); return np.where(x<=0.0031308,12.92*x,1.055*x**(1/2.4)-0.055)
tiles=[('none',lin),('amount 30 size 20',grain(lin,0.3,0.2)),('amount 60 size 50',grain(lin,0.6,0.5)),('amount 100 size 100',grain(lin,1,1))]
sheet=Image.new('RGB',(1200,840),'black'); d=ImageDraw.Draw(sheet)
for i,(nm,t) in enumerate(tiles):
    x,y=(i%2)*600,(i//2)*420; sheet.paste(Image.fromarray((enc(t)*255+.5).astype(np.uint8)),(x,y+20)); d.text((x+4,y+4),nm,fill='white')
sheet.save('grain.png')
