"""Geometry for Lookout. Coordinates are the 3200-unit orthographic art board,
positive depth faces camera. Actual 3D closed profiles with sculpted front and
rear, individually pivoted joints. Logo.jpg is the immutable color reference."""
from pathlib import Path
import json, struct, math
import numpy as np
from scipy.interpolate import PchipInterpolator as Curve
from PIL import Image

tex=np.asarray(Image.open('Logo.jpg').convert('RGB'))
def sample(x,y):
    def gather(dx,dy):return tex[np.clip(np.rint(y*1.28+dy),0,4095).astype(int),np.clip(np.rint(x*1.28+dx),0,4095).astype(int)].astype(float)
    return (gather(0,0)*4+gather(-2,1)+gather(1,2)+gather(2,-1)+gather(-1,-2))/8
def sat(x):return np.clip(x,0.,1.)
def mix(a,b,t):return a+(b-a)*t
def v3(x,y,z):return np.stack(np.broadcast_arrays(x,y,z),axis=-1)
def smooth(a,b,v):
    u=sat((v-a)/(b-a))
    return u*u*(3-2*u)
def gaussian(x,w):return np.exp(-(x/w)**2)
def curve(xs,ys,x):return Curve(xs,ys)(np.clip(x,min(xs),max(xs)))
def col(a,b,t):return mix(np.array(a,dtype=float), np.array(b,dtype=float),sat(t)[...,None])
def sock(c,d,weight):return mix(c,d,weight[...,None])
def closeGrid(m,n,wrap,caps):
    off=np.arange(m*n).reshape(m,n)
    r=off[:-1,:] if wrap else off[:-1,:-1]
    a=r.ravel()
    b=np.roll(off,-1,1)[:-1].ravel() if wrap else a+1
    faces=[np.stack([a,a+n,b],1),np.stack([b,a+n,b+n],1)]
    if caps:
        for row in [off[0],off[-1][::-1]]:
            faces+=[np.stack([row[0]+row[1:-1]*0,row[1:-1],row[2:]],1)]
    return np.concatenate(faces).astype('<u4')
parts=[]
def mesh(name,parent,pivot,p,c,shape=None,wrap=True,caps=True,flip=False):
    m,n=p.shape[:2]
    f=closeGrid(m,n,wrap,caps)
    if flip:f=f[:,::-1]
    a=np.zeros([m,n,7,4],dtype='<f4')
    a[:,:,0,:3]=p
    a[:,:,0,3]=1
    a[:,:,1,:3]=np.clip(c/255.,0,1)
    a[:,:,1,3]=1
    for i,k in enumerate(['Jaw','Round','Wide','Blink','Smile']):
        if shape and k in shape:a[:,:,i+2,:3]=shape[k]
    assert np.isfinite(a).all(),name
    parts.append((dict(name=name,parent=parent,pivot=pivot,count=m*n,indices=int(f.size)),a,f))
def ring(rows,n,m,vertical=True):
    rows=np.array(rows,dtype=float)
    # front half gets more angular samples than the hidden surface
    u=np.r_[np.linspace(-np.pi/2,np.pi/2,n+1),np.linspace(np.pi/2,1.5*np.pi,max(12,n//4)+1)[1:-1]][None,:]
    q=np.linspace(0,1,m)[:,None]
    t=mix(rows[0,0],rows[-1,0],.5-.5*np.cos(np.pi*q))
    if m>=90:t=mix(t,mix(rows[0,0],rows[-1,0],q),.60)
    l,r,d,w=np.moveaxis(Curve(rows[:,0],rows[:,1:])(t),-1,0)
    v=(l+r)*.5+(r-l)*.5*np.sin(u)
    x,y=(v,t+u*0) if vertical else (t+u*0,v)
    z=d+np.cos(u)*w
    return x,y,z,np.cos(u)+t*0,np.sin(u)+t*0
def part(name,parent,pivot,rows,n,m,vertical=True,adjust=None,base=(170,113,68)):
    x,y,z,d,h=ring(rows,n,m,vertical)
    c=sample(x,y)
    back=np.array(base)*(0.64+0.24*sat(d+1)+.12*(1-h*h))[...,None]
    # The rear is inferred. Avoid projecting the facial details or ground onto it.
    c=sock(c,back,smooth(.05,-.28,d))
    c=sock(c,back,smooth(236,251,np.min(c,axis=2))*smooth(.65,.02,d))
    if adjust is not None:z,c=adjust(x,y,z,c,d,h)
    if name=="ArmLow":
        armEdge=smooth(.3,-.2,d)*smooth(1480,1700,y)
        c=sock(c,col([109,58,30],[184,112,62],smooth(0,1,h)),armEdge*.7)
    if name=="Chest":
        c=sock(c,col([155,98,54],[189,125,72],smooth(1320,1510,y)),smooth(1420,1330,y)*smooth(1720,1590,x)*smooth(.64,.18,d))
    mesh(name,parent,pivot,v3(x,y,z),c,flip=not vertical)
def save():
    info=json.dumps([i for i,a,f in parts],ensure_ascii=False,separators=(',',':')).encode()
    with open('Kangaroo.rig','wb') as file:
        file.write(b'ROO3'+struct.pack('<I',len(info))+info)
        for i,a,f in parts:
            file.write(a.tobytes());file.write(f.tobytes())
    print(len(parts),'meshes',sum(i['count'] for i,a,f in parts),'vertices',sum(i['indices']//3 for i,a,f in parts),'tris')

# The rest of the stance is fixed at the ground. Hands swing over the chest;
# fill the small newly revealed areas under the gloves with the belly material.
def trunk(x,y,z,c,d,h):
    side=curve([1300,1440,1550,1720,1840,1980,2140,2270,2400,2510],[1665,1480,1430,1430,1480,1520,1540,1550,1600,1740],y)
    chest=curve([1320,1500,1840,2020,2160,2350,2510],[1840,1795,1765,1710,1680,1630,1590],y)
    shade=col([135,78,45],[200,134,81],smooth(2310,1650,y))
    belly=col([112,75,60],[192,163,145],smooth(1550,2040,x))
    belly*= (1-.23*smooth(2180,2670,y))[...,None]
    skin=sock(shade,belly,smooth(chest-110,chest+116,x))
    arm=smooth(side-42,side+25,x)*smooth(1380,1550,y)*smooth(2140,1930,y)*smooth(1810,1640,x)
    gl=smooth(1500,1604,x)*smooth(1770,1840,y)*smooth(2570,2509,y)
    gl=np.maximum(gl,smooth(1980,2043,x)*smooth(1460,1501,y)*smooth(1920,1790,y))
    skin*= (1+0.045*np.sin((x-1520)/160)-0.13*smooth(1944,2112,x))[...,None]
    skin+=np.random.default_rng(67).normal(0,1.3,size=x.shape)[...,None]
    glue=smooth(100,48,c[...,1])*smooth(80,170,c[...,0])
    mask=np.maximum(arm,np.maximum(gl,glue*smooth(1250,1580,x)*smooth(1770,1860,y)))
    c=sock(c,skin,mask*sat((d+.10)*6))
    # Blended fur underneath the mobile face at both sides of the neck
    neck=col([145,88,52],[151,115,91],smooth(1710,1960,x))
    c=sock(c,neck,smooth(1280,1120,y))
    c=sock(c,neck,smooth(1380,1314,y)*smooth(.40,.02,d))
    c=sock(c,skin,smooth(1700,1825,y)*smooth(2070,2020,y)*smooth(1550,1670,x))
    c=sock(c,skin,smooth(1780,1850,y)*smooth(2150,2030,y)*smooth(1550,1600,x)*smooth(1730,1680,x))
    c=sock(c,skin,smooth(1530,1700,y)*smooth(1900,1780,y)*smooth(2000,2056,x))
    return z,c
part('Chest','',[1610,2260,0],[
 (1030,1910,1915,60,5),(1100,1795,2070,55,112),(1210,1753,2124,50,190),
 (1252,1750,2112,45,193),(1300,1716,2104,46,194),(1345,1640,2107,40,210),
 (1378,1418,2104,30,245),(1420,1317,2093,20,275),(1500,1209,2060,5,300),
 (1640,1087,2065,-24,355),(1700,1042,2062,-28,370),(1840,1005,2100,-40,399),
 (1960,1000,2110,-48,418),(2110,1024,2116,-55,437),(2260,1070,2139,-50,436),
 (2370,1170,2137,-42,396),(2490,1336,2095,-25,305),(2550,1428,2037,-14,235),
 (2610,1550,1944,-8,170),(2640,1614,1864,-6,110),(2659,1740,1744,0,3)],98,151,adjust=trunk)
part('Tail','',[999,2565,-255],[
 (-121,2663,2666,-430,1),(-95,2639,2697,-424,29),(-4,2623,2730,-419,53),
 (100,2621,2748,-405,63),(350,2625,2787,-387,78),(650,2648,2836,-368,94),
 (815,2658,2850,-330,99),(859,2650,2847,-304,110),(929,2540,2836,-275,142),
 (1000,2350,2780,-252,171),(1160,2050,2470,-225,177),(1250,2220,2223,-220,2)
],36,94,False)
part('Thigh','',[1270,2390,195],[
 (1538,1295,1297,100,2),(1585,1152,1415,117,107),(1730,1028,1485,145,185),
 (1920,981,1549,187,240),(2020,974,1560,190,258),(2225,979,1547,185,247),
 (2400,971,1496,173,212),(2540,935,1416,161,175),(2650,896,1347,150,148),
 (2720,912,1304,148,145),(2800,975,1278,147,127),(2860,970,1311,146,128),
 (2930,956,1210,150,85),(2960,1070,1073,150,1)],82,106)
part('FootNear','',[1115,2870,159],[
 (949,2910,2912,150,1),(968,2852,2952,162,45),(1012,2800,2964,163,69),
 (1115,2750,2978,168,110),(1230,2776,2988,178,106),(1290,2842,2998,192,77),
 (1350,2888,3009,205,65),(1580,2955,3054,243,55),(1780,2997,3098,260,60),
 (1884,3011,3132,281,72),(1995,2993,3168,299,86),(2117,2989,3190,314,92),
 (2254,3009,3213,342,92),(2370,3057,3220,364,90),(2460,3110,3218,373,61),
 (2510,3160,3209,384,29),(2519,3184,3186,388,1)],42,125,False,base=(144,110,95))
part('LegFar','',[1596,2520,-320],[
 (2260,1580,1583,-308,2),(2410,1513,1811,-319,157),(2520,1540,1781,-325,134),
 (2620,1517,1724,-333,103),(2700,1458,1730,-337,113),(2740,1430,1773,-342,126),
 (2793,1425,1710,-355,92),(2824,1461,1685,-362,67),(2838,1514,1517,-360,1)],37,51,base=(111,81,66))
part('FootFar','',[1596,2770,-343],[
 (1424,2776,2779,-353,2),(1435,2740,2807,-351,32),(1485,2700,2823,-351,73),
 (1650,2721,2841,-334,80),(1740,2731,2848,-326,70),(1850,2764,2860,-315,54),
 (2100,2810,2890,-296,43),(2350,2839,2920,-270,46),(2440,2840,2934,-263,53),
 (2520,2829,2949,-246,73),(2600,2796,2961,-230,88),(2690,2783,2974,-205,98),
 (2800,2800,2990,-190,88),(2920,2850,3006,-165,85),(3035,2931,3014,-140,59),
 (3072,2970,3005,-122,23),(3076,2989,2991,-120,2)],36,103,False,base=(111,81,66))
# Arms and gloves use true cylindrical cross sections, with separate pivots.
def neararm(x,y,z,c,d,h):
    skin=col([168,97,52],[204,134,76],smooth(1540,1830,y))
    skin*= (1-.44*smooth(1830,2010,y))[...,None]
    unpainted=(sat((c[...,0]-c[...,1]*1.7-20)/18)*smooth(1780,1830,y))
    return z,sock(c,skin,np.maximum(smooth(1870,1945,y),unpainted))
part('ArmLow','Chest',[1515,1628,325],[
 (1430,1535,1538,273,1),(1470,1460,1640,288,58),(1577,1394,1691,310,133),
 (1690,1394,1655,343,120),(1820,1472,1633,388,91),(1900,1550,1716,430,86),
 (1980,1655,1770,452,61),(2010,1733,1736,450,1)],49,58,adjust=neararm)
def glove(x,y,z,c,d,h):
    # Preserve the real white boxing cuff label. Hide clothing behind the wrist seam.
    mask=(c[...,0]<1.86*c[...,1]+32)&(c[...,1]>29)
    # Label is printed at a diagonal, including the shadowed black lettering.
    mask=mask&~((x>1724)&(x<1883)&(y>1900)&(y<2090)&((c[...,1]>110)|(c[...,0]<68)))
    c=sock(c,col([96,3,8],[224,6,16],sat(d)),mask*1.)
    return z,c
part('GloveLow','ArmLow',[1720,1960,505],[
 (1857,1804,1808,522,2),(1866,1762,1833,527,25),(1890,1716,1843,532,65),
 (1932,1722,1854,536,82),(1963,1617,1860,538,103),(1987,1611,1869,547,127),
 (2010,1617,1930,554,144),(2040,1626,1976,563,158),(2075,1647,2025,568,175),
 (2110,1658,2067,574,189),(2165,1684,2080,586,205),(2230,1685,2078,581,205),
 (2300,1706,2086,575,189),(2360,1732,2071,562,177),(2420,1767,2019,546,134),
 (2470,1790,1952,540,81),(2498,1838,1873,530,22),(2499,1853,1855,530,2)],128,157,adjust=glove,base=(155,7,18))
def fararm(x,y,z,c,d,h):
    v=smooth(2260,2320,x)
    skin=col([145,85,45],[94,43,20],smooth(1490,1670,y))
    armcolor=sock(c,skin,np.maximum.reduce([v,smooth(70,110,c[...,1]),smooth(2130,2030,x)]))
    armcolor=sock(armcolor,skin,smooth(109,192,armcolor[...,0]))
    return z,armcolor
part('ArmHigh','Chest',[1995,1586,-9],[
 (1870,1570,1572,-62,2),(1930,1510,1660,-57,79),(2055,1490,1711,-24,103),
 (2130,1495,1681,1,96),(2210,1520,1656,17,64),(2240,1540,1650,33,50),
 (2277,1515,1627,48,52),(2330,1477,1551,60,39),(2350,1510,1512,66,2)],46,59,False,adjust=fararm)
part('GloveHigh','ArmHigh',[2350,1480,156],[
 (1044,2560,2563,153,3),(1054,2516,2634,158,61),(1080,2471,2683,167,108),
 (1110,2395,2734,181,142),(1140,2355,2770,188,174),(1200,2337,2798,210,197),
 (1240,2336,2796,218,201),(1310,2334,2747,205,192),(1350,2342,2718,197,180),
 (1380,2336,2694,184,170),(1440,2266,2619,165,145),(1470,2251,2517,152,126),
 (1500,2263,2505,146,108),(1540,2305,2486,143,96),(1570,2353,2472,139,63),
 (1595,2410,2456,135,22),(1598,2435,2438,130,1)],67,92,adjust=glove,base=(159,3,16))

def ear(x,y,z,c,d,h):
    top=smooth(262,197,y) if np.mean(x)<1800 else smooth(145,92,y)
    rear=col([159,99,59],[121,73,36],smooth(.15,-.13,d))
    c=sock(c,rear,top*smooth(0.95,-0.15,d)*.52)
    c=sock(c,col([139,77,40],[200,138,81],sat(d)),smooth(209,239,c[...,0])*smooth(.45,0,d))
    return z-97*sat(d)**4,c
part('EarLeft','Head',[1710,536,206],[
 (199,1345,1351,140,2),(206,1302,1438,142,27),(240,1264,1559,149,77),
 (265,1265,1615,152,89),(330,1302,1693,159,111),(390,1325,1731,160,114),
 (432,1345,1751,169,114),(482,1397,1772,175,105),(539,1526,1800,181,81),
 (570,1592,1808,188,75),(620,1630,1790,201,66),(662,1712,1716,203,2)],61,82,adjust=ear)
part('EarRight','Head',[2012,528,171],[
 (90,2208,2214,60,3),(100,2166,2256,61,37),(127,2101,2280,67,77),
 (171,2035,2281,69,98),(221,1984,2276,73,111),(297,1947,2288,88,123),
 (350,1935,2279,105,116),(398,1929,2244,117,104),(450,1920,2181,125,90),
 (510,1908,2111,139,81),(558,1923,2089,155,65),(605,2000,2004,165,2)],58,83,adjust=ear)
# Two rings meet at the mouth line. The muzzle, brow and jaw are not flat:
# their depths are sculpted as continuous parts of the head cross-sections.
skull=np.array([
(452,1975,1980,225,3),(462,1894,2049,228,63),(472,1791,2070,231,101),
(505,1708,2108,236,148),(552,1651,2144,247,207),(610,1624,2192,252,242),
(700,1578,2262,260,279),(749,1556,2285,263,295),(778,1539,2280,263,299),
(839,1526,2305,265,315),(900,1540,2294,268,322),(936,1538,2277,268,318),
(969,1547,2257,269,314),(1026,1588,2220,268,310),(1080,1643,2192,265,287),
(1108,1673,2181,262,283),(1145,1705,2168,255,261),(1196,1740,2141,243,224),
(1230,1760,2115,226,177),(1258,1822,2081,212,142),(1286,1916,1981,204,65),
(1290,1958,1961,203,2)],float)
sk=Curve(skull[:,0],skull[:,1:])
def relief(x,y,w):
    bridge=gaussian(x-(1940+.14*(y-630)),183)*gaussian(y-910,290)*173
    pad=gaussian(x-1990,209)*gaussian(y-1015,216)*141
    tip=gaussian(x-2001,132)*gaussian(y-1028,101)*102
    eyes=gaussian(x-1737,73)*gaussian(y-650,91)+gaussian(x-2086,66)*gaussian(y-605,80)
    return (bridge+pad+tip+38*eyes)*smooth(.02,.48,w)*smooth(1290,1190,y)
def skinDepth(x,y):
    lo,hi,o,r=np.moveaxis(sk(np.clip(y,452,1290)),-1,0)
    d=np.sqrt(sat(1-((x-(lo+hi)*.5)/((hi-lo)*.5))**2))
    return o+r*d+relief(x,y,d)
def lipline(x):
    return curve([1673,1710,1740,1780,1800,1834,1860,1905,1925,1960,1983,2007,2020,2040,2075,2101,2122,2144,2161,2181],
                 [1108,1058,1076,1116,1149,1176,1190,1207,1206,1194,1178,1154,1165,1179,1186,1177,1163,1138,1113,1108],x)
def lipdeform(x,d,y,part):
    # The lower jaw opens in an arc. Round pulls the corners inward and forward;
    # wide and smile move them independently of jaw opening.
    u=(x-1963)/206
    q=np.sqrt(sat(1-u*u))
    support=smooth(0,.51,d)*smooth(844,1096,y)*smooth(1300,1250,y)
    soft=smooth(0,.62,d)*gaussian((y-1123),112)*smooth(1286,1215,y)
    # Smooth the central notch into a continuous jaw/tongue when a vowel opens.
    notch=(1202-13*u-21*u*u-lipline(x))*gaussian((x-1985),132)
    lift=smooth(1268,1120,y)
    j=v3(-10*q*part,q*(part*141-14)+(1.36*part-.26)*notch*lift*smooth(0,.3,q),q*(-34*part+7))*support[...,None]
    o=v3(-u*99,8*u*u+(part-.5)*22*q+(.63-.23*part)*notch*lift*smooth(0,.3,q),64*q)*soft[...,None]
    i=v3(u*34,-14*u*u+(part-.5)*8*q+(.21+.21*part)*notch*lift*smooth(0,.3,q),3*q)*soft[...,None]
    s=v3(u*22,-50*u*u-8*q,11*q)*soft[...,None]
    return {'Jaw':j,'Round':o,'Wide':i,'Smile':s}
u=np.r_[np.linspace(-np.pi/2,np.pi/2,246+1),np.linspace(np.pi/2,np.pi*1.5,55)[1:-1]][None,:]
d=np.cos(u)
xr=1927+254*np.sin(u)
seam=lipline(xr)
mouthFalloff=smooth(-.01,.32,d)
for side,rows in enumerate([np.linspace(452,1108,160),np.linspace(1108,1290,46)]):
    y=rows[:,None]+d*0
    l,r,cz,rad=np.moveaxis(sk(y),-1,0)
    x=(l+r)/2+(r-l)*.5*np.sin(u)
    offs=mouthFalloff*(seam-1108)*np.where(y<1108,smooth(855,1108,y),(1290-y)/182)
    yy=y+offs
    z=cz+rad*d+relief(x,yy,d)
    c=sample(x,yy)
    c=sock(c,col([135,78,43],[205,149,91],sat((np.sin(u)+1)*.54)),smooth(.13,-.23,d)+y*0)
    c=sock(c,col([150,92,55],[205,147,101],sat((x-1560)/550)),smooth(236,248,c.min(axis=2))*smooth(.59,.09,d))
    # Asymmetric crown, behind the ears.
    c=sock(c,col([99,53,29],[179,123,74],smooth(2130,1850,x)),smooth(519,470,yy)*smooth(1980,2090,x))
    c=sock(c,col([144,91,59],[164,130,111],smooth(1750,1920,x)),smooth(1188,1282,yy)*smooth(.58,.08,d))
    c=sock(c,col([158,100,63],[170,130,108],smooth(1740,1930,x)),smooth(1160,1200,y)*smooth(.44,0,d))
    # The underside stays shaded as the chin lifts from the neck.
    underside=col([138,85,49],[124,98,83],smooth(1810,2030,x))
    c=sock(c,underside,smooth(1226,1279,y)*smooth(.87,.02,d))
    sh=lipdeform(x,d,y,side)
    sh['Smile'][:,:,1]-=gaussian(y-865,136)*(gaussian(x-1600,95)+gaussian(x-2240,85))*29*sat(d)
    mesh(['Head','Chin'][side],'Chest' if not side else 'Head',[1920,1150,279] if not side else [1930,1108,438],v3(x,yy,z),c,sh,True,False)
    if not side:up=(v3(x,yy,z)[-1:],{k:a[-1:] for k,a in sh.items()})
    else:low=(v3(x,yy,z)[:1],{k:a[:1] for k,a in sh.items()})
# A flexible recessed mouth lining bridges exactly the same vertices as the two lips.
t=np.linspace(0,1,23)[:,None,None]
k=np.sin(t*np.pi)[...,0]
X=up[0][...,0]
inside=up[0]+v3(k*0,k*0,-k*22)
sh={key:mix(up[1][key],low[1][key],t) for key in up[1]}
ch=col([47,17,12],[76,18,16],t[...,0]+X*0)
tongue=smooth(.58,.73,t[...,0]-.12*((X-1970)/122)**2)*smooth(157,126,np.abs(X-1970))
ch=sock(ch,col([214,107,86],[135,42,34],sat(.3+1.8*(t[...,0]-.59)+.33*((X-1970)/128)**2)),tongue)
ch*= (1-.36*sat((t[...,0]-.82)/.18))[...,None]
mesh('Mouth','Head',[1963,1120,475],inside,ch,sh,True,False)
# Upper eyelid domes. Fold onto the brow when open and roll over the sclera.
for name,xs,top,bot in [
('LidLeft',[1663,1668,1678,1695,1714,1738,1759,1776,1793,1806],
 [692,657,620,591,574,564,566,574,598,640],[692,716,733,740,735,719,706,687,670,640]),
('LidRight',[2010,2017,2031,2044,2064,2086,2109,2128,2146,2153],
 [580,557,535,527,526,533,547,568,609,659],[580,593,604,615,638,653,673,686,684,659])]:
    x=np.linspace(xs[0],xs[-1],49)[None,:]+np.zeros((17,1))
    a,b=curve(xs,top,x),curve(xs,bot,x)
    f=np.linspace(0,1,17)[:,None]
    y=a+(b-a)*.00005*f
    p=v3(x,y,skinDepth(x,y)-7)
    eyec=col([101,53,29],[173,110,65],np.sin(f*2.75)*.78+.06*np.cos(x/13))
    eyec=sock(eyec,np.array([64,31,19]),smooth(.84,.99,f))
    end=a-2+(b+2-a)*f
    target=v3(x,end,skinDepth(x,end)+8+8*np.sin(f*3.14))
    mesh(name,'Head',[int(xs[4]),int(top[4]),511],p,eyec,{'Blink':target-p},False,False)
save()
