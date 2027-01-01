#!/bin/sh
# Drive both servers with the pinned libdraw client on a private X display.
set -eu
bin=$(cd "$(dirname "${NINE:-zig-out/bin/9}")" && pwd)
tmp=$(mktemp -d)
server=
cleanup() {
    if [ -n "$server" ]; then
        kill "$server" 2>/dev/null || :
        wait "$server" || :
    fi
    rm -rf "$tmp"
}
trap cleanup EXIT
cat >"$tmp/client.c" <<'C'
#include <u.h>
#include <libc.h>
#include <draw.h>
#include <mouse.h>
void sample(Image *base, char *what) {
    uchar p[256];
    int x;
    if(unloadimage(base,base->r,p,sizeof p)!=sizeof p)
        sysfatal("unload: %r");
    print("%s",what);
    for(x=0;x<8;x++)
        print(" %.2ux",p[4*(3*8+x)]);
    print("\n");
}
void refreshwindows(void) {
    int ref;
    Image *base,*lower,*upper,*patch;
    Screen *s;
    int fd=open("src/font/lucm/latin1.9",OREAD);
    Subfont *sub=readsubfont(display,nil,fd,0);
    if(!sub)sysfatal("readsubfont: %r");
    close(fd);
    Font *f=mkfont(sub,0);
    if(!f)sysfatal("mkfont: %r");
    for(ref=Refbackup;ref<=Refmesg;ref++){
        print("refresh %d\n",ref);
        base=allocimage(display,Rect(0,0,8,8),XRGB32,0,DBlack);
        s=allocscreen(base,display->black,0);
        lower=allocwindow(s,Rect(1,1,7,7),ref,DWhite);
        upper=allocwindow(s,Rect(2,2,5,5),Refbackup,DBlack);
        if(!lower || !upper)sysfatal("windows: %r");
        Image *copy=allocimage(display,base->r,XRGB32,0,0x444444ff);
        draw(copy,lower->r,lower,nil,lower->r.min);
        sample(copy,"obscured source");
        Point box[]={{1,1},{7,1},{7,7},{1,7}};
        draw(copy,copy->r,display->black,nil,ZP);
        fillpoly(copy,box,4,1,lower,box[0]);
        sample(copy,"obscured fillpoly");
        draw(copy,copy->r,display->black,nil,ZP);
        string(copy,Pt(0,-4),lower,Pt(0,-4),f,"A");
        sample(copy,"obscured text");
        stringbg(copy,Pt(0,-4),display->black,ZP,f,"A",lower,Pt(0,-4));
        sample(copy,"obscured text background");
        Screen *other=allocscreen(copy,lower,0);
        Image *inside=allocwindow(other,copy->r,Refbackup,0x666666ff);
        freeimage(inside);
        sample(copy,"obscured fill");
        freescreen(other);
        draw(lower,Rect(1,3,2,4),display->black,nil,ZP);
        draw(lower,Rect(5,3,6,4),lower,nil,Pt(1,3));
        sample(base,"obscured self copy");
        draw(upper,upper->r,display->white,nil,ZP);
        draw(lower,lower->r,display->black,nil,ZP);
        bottomwindow(upper);
        sample(base,"lower exposed");
        draw(copy,lower->r,lower,nil,lower->r.min);
        sample(copy,"exposed source");
        draw(copy,copy->r,display->white,nil,ZP);
        line(copy,Pt(1,3),Pt(6,3),0,0,0,lower,Pt(1,3));
        sample(copy,"window line source");
        Point pts[2]={Pt(1,3),Pt(6,3)};
        poly(copy,pts,2,0,0,0,lower,Pt(1,3));
        sample(copy,"window poly source");
        freeimage(copy);
        topwindow(upper);
        draw(upper,upper->r,display->black,nil,ZP);
        draw(lower,lower->r,display->white,nil,ZP);
        topwindow(lower);
        sample(base,"lower raised");
        topwindow(upper);
        if(originwindow(upper,Pt(-2,-2),Pt(4,2))<0)
            sysfatal("origin: %r");
        sample(base,"upper moved");
        draw(lower,lower->r,display->white,nil,ZP);
        freeimage(upper);
        sample(base,"upper freed");
        draw(lower,lower->r,display->black,nil,ZP);
        patch=allocwindow(s,Rect(3,2,6,5),ref,DNofill);
        if(!patch)sysfatal("patch: %r");
        sample(base,"unfilled");
        freeimage(patch);
        freeimage(lower);
        freescreen(s);
        freeimage(base);
    }
    freefont(f);
    // A group already in order never exposes its lower window.
    for(ref=Refnone;ref<=Refmesg;ref++){
        base=allocimage(display,Rect(0,0,8,8),XRGB32,0,DBlack);
        s=allocscreen(base,display->black,0);
        lower=allocwindow(s,Rect(1,1,7,7),Refbackup,DWhite);
        upper=allocwindow(s,Rect(2,2,5,5),ref,DBlack);
        Image *front[]={upper,lower};
        Image *rear[]={lower,upper};
        topnwindows(front,2);
        sample(base,"group front");
        draw(upper,upper->r,display->black,nil,ZP);
        bottomnwindows(rear,2);
        sample(base,"group rear");
        Image *third=allocwindow(s,Rect(3,1,7,6),Refbackup,0x777777ff);
        topnwindows(front,2);
        sample(base,"group raised");
        bottomnwindows(rear,2);
        sample(base,"group lowered");
        freeimage(third);
        freeimage(upper);
        freeimage(lower);
        freescreen(s);
        freeimage(base);
    }
}
void fillwindows(void) {
    Image *base,*tile,*win;
    Screen *s;
    base=allocimage(display,Rect(0,0,8,8),XRGB32,0,DWhite);
    tile=allocimage(display,Rect(0,0,2,1),XRGB32,1,DBlack);
    if(!base || !tile)sysfatal("alloc: %r");
    draw(tile,Rect(1,0,2,1),display->white,nil,ZP);
    s=allocscreen(base,tile,0);
    if(!s)sysfatal("screen: %r");
    sample(base,"allocated");
    win=allocwindow(s,Rect(1,1,4,5),Refbackup,DBlack);
    if(!win)sysfatal("window: %r");
    sample(base,"created");
    if(originwindow(win,Pt(0,0),Pt(5,1))<0)sysfatal("move: %r");
    sample(base,"moved");
    freeimage(win);
    sample(base,"deleted");
    win=allocwindow(s,Rect(1,1,7,5),Refbackup,DWhite);
    draw(tile,tile->r,display->black,nil,ZP);
    freeimage(win);
    sample(base,"fill changed");
    win=allocwindow(s,Rect(1,1,6,5),Refbackup,DBlack);
    draw(tile,tile->r,display->white,nil,ZP);
    freeimage(tile);
    freeimage(win);
    sample(base,"fill freed");
    freescreen(s);
    tile=allocimage(display,Rect(3,2,5,6),XRGB32,0,DWhite);
    s=allocscreen(base,tile,0);
    win=allocwindow(s,Rect(0,0,8,8),Refbackup,DBlack);
    if(!win)sysfatal("clipped window: %r");
    freeimage(win);
    sample(base,"clipped fill");
    freeimage(tile);
    freescreen(s);
    freeimage(base);
}
void drawbase(void) {
    Image *base,*bottom,*top,*snapshot;
    Screen *s;
    uchar row[32];
    base=allocimage(display,Rect(0,0,8,8),XRGB32,0,DBlack);
    snapshot=allocimage(display,base->r,XRGB32,0,DBlack);
    s=allocscreen(base,display->black,0);
    draw(base,Rect(0,0,2,7),display->white,nil,ZP);
    sample(base,"direct background");
    bottom=allocwindow(s,Rect(1,1,7,6),Refbackup,DWhite);
    top=allocwindow(s,Rect(2,1,5,6),Refbackup,DWhite);
    if(!bottom || !top)sysfatal("base windows: %r");
    draw(bottom,bottom->r,display->black,nil,ZP);
    draw(top,top->r,display->black,nil,ZP);
    draw(base,Rect(1,3,4,4),display->white,nil,ZP);
    sample(base,"direct covering both");
    bottomwindow(top);
    sample(base,"direct uncovered");
    topwindow(top);
    sample(base,"direct raised");
    if(originwindow(top,Pt(-2,1),Pt(4,1))<0)sysfatal("move: %r");
    sample(base,"direct moved");
    memset(row,255,sizeof row);
    if(loadimage(base,Rect(0,3,8,4),row,sizeof row)!=sizeof row)sysfatal("load: %r");
    sample(base,"direct load");
    draw(top,top->r,display->black,nil,ZP);
    draw(snapshot,snapshot->r,base,nil,ZP);
    sample(snapshot,"base as source");
    freeimage(top);
    sample(base,"direct deleted");
    freeimage(bottom);
    sample(base,"direct background restored");
    bottom=allocwindow(s,base->r,Refbackup,DBlack);
    if(!bottom)sysfatal("new base: %r");
    {
        Screen *nested=allocscreen(bottom,display->black,0);
        Image *inside=allocwindow(nested,Rect(2,2,6,6),Refbackup,DWhite);
        if(!inside)sysfatal("nested window: %r");
        line(base,Pt(0,3),Pt(4,3),Endsquare,Endsquare,0,display->white,ZP);
        fillellipse(base,Pt(4,3),1,1,display->black,ZP);
        sample(base,"nested shapes");
        freeimage(inside);
        sample(base,"nested freed");
        freescreen(nested);
    }
    freeimage(bottom);
    freescreen(s);
    freeimage(base);
    freeimage(snapshot);
}
void moveclip(int restack) {
    for(int ref=Refbackup;ref<=Refmesg;ref++){
        Image *base=allocimage(display,Rect(0,0,8,8),XRGB32,0,0x555555ff);
        Screen *s=allocscreen(base,display->black,0);
        Image *win=allocwindow(s,Rect(0,1,4,6),ref,DWhite);
        draw(win,Rect(0,1,1,6),display->black,nil,ZP);
        Image *cover=allocwindow(s,Rect(0,1,1,6),Refbackup,DBlack);
        freeimage(cover);
        draw(win,win->r,display->white,nil,ZP);
        draw(win,Rect(1,1,3,6),display->black,nil,ZP);
        replclipr(base,0,Rect(2,0,8,8));
        sample(base,"before clipped move");
        if(restack)topwindow(win);
        if(originwindow(win,Pt(-3,-1),Pt(4,1))<0)sysfatal("move: %r");
        sample(base,"after clipped move");
        replclipr(base,0,base->r);
        sample(base,"expanded after move");
        freeimage(win);
        freescreen(s);
        freeimage(base);
    }
}
void unloadclip(int useDraw) {
    // Read a clear window, one hidden-window pixel, the entire
    // partially obscured window, then a clear child on that window.
    // Draw additionally tests destination and mask clipping, then
    // disjoint and overlapping self-copies and primitive sources.
    for(int mode=0;mode<(useDraw?13:4);mode++){
        Image *base=allocimage(display,Rect(0,0,8,8),XRGB32,0,0x555555ff);
        Screen *s=allocscreen(base,display->black,0);
        Image *win=allocwindow(s,Rect(1,1,5,6),Refbackup,DWhite);
        if(originwindow(win,Pt(1,1),Pt(0,1))<0)sysfatal("offset move: %r");
        Image *cover=nil;
        if(mode)cover=allocwindow(s,Rect(3,1,4,6),Refbackup,DBlack);
        if(mode!=3)draw(win,win->r,display->black,nil,ZP);
        Rectangle r=mode==1?Rect(1,3,2,4):win->r;
        uchar data[80];
        Screen *nested=mode==3?allocscreen(win,display->white,0):nil;
        Image *child=nested?allocwindow(nested,win->r,Refbackup,DBlack):win;
        if(!useDraw){
            if(unloadimage(child,r,data,sizeof data)!=Dx(r)*Dy(r)*4)sysfatal("unload: %r");
        }else if(mode>=8){
            Image *dst=allocimage(display,base->r,XRGB32,0,DWhite);
            Point pts[]={{1,1},{5,1},{5,6},{1,6}};
            if(mode==8)fillpoly(dst,pts,4,1,child,pts[0]);
            if(mode==9)fillellipse(dst,Pt(3,3),1,2,child,Pt(3,3));
            if(mode==10)fillarc(dst,Pt(3,3),2,2,child,Pt(3,3),0,90);
            if(mode>=11){
                int fd=open("src/font/lucm/latin1.9",OREAD);
                Subfont *sub=readsubfont(display,nil,fd,0);
                if(!sub)sysfatal("readsubfont: %r");
                close(fd);
                Font *f=mkfont(sub,0);
                if(!f)sysfatal("mkfont: %r");
                if(mode==11)string(dst,Pt(0,-4),child,Pt(0,-4),f,"A");
                else stringbg(dst,Pt(0,-4),display->black,ZP,f,"A",child,Pt(0,-4));
                freefont(f);
            }
            freeimage(dst);
        }else if(mode>=6){
            draw(win,Rect(2,3,mode==6?3:4,4),win,nil,Pt(1,3));
        }else{
            Image *dst=allocimage(display,base->r,XRGB32,0,DWhite);
            Image *mask=allocimage(display,base->r,GREY1,0,DWhite);
            if(mode==4)replclipr(dst,0,Rect(0,0,1,8));
            if(mode==5)replclipr(mask,0,Rect(1,0,2,8));
            gendraw(dst,Rect(0,0,Dx(r),Dy(r)),child,r.min,mask,ZP);
            freeimage(mask);
            freeimage(dst);
        }
        if(nested){ freeimage(child); freescreen(nested); }
        if(cover)freeimage(cover);
        draw(win,win->r,display->white,nil,ZP);
        replclipr(base,0,Rect(2,0,8,8));
        if(originwindow(win,win->r.min,Pt(4,1))<0)sysfatal("move: %r");
        sample(base,useDraw?"moved after draw":"moved after unload");
        freeimage(win);
        freescreen(s);
        freeimage(base);
    }
}
void loadclip(int compressed) {
    // Clear, partial row, full row, nested child, and clipped base.
    // A later move reveals which pixels reached the saved image.
    for(int mode=0;mode<5;mode++){
        Image *base=allocimage(display,Rect(0,0,8,8),XRGB32,0,0x555555ff);
        Screen *s=allocscreen(base,display->black,0);
        Image *win=allocwindow(s,Rect(1,1,5,6),Refbackup,DWhite);
        if(originwindow(win,Pt(1,1),Pt(0,1))<0)sysfatal("offset: %r");
        Image *cover=mode?allocwindow(s,Rect(3,1,4,6),Refbackup,DBlack):nil;
        Screen *nested=mode==3?allocscreen(win,display->white,0):nil;
        Image *child=nested?allocwindow(nested,win->r,Refbackup,DWhite):win;
        Rectangle r=Rect(1,3,mode==1?2:5,4);
        int n=4*Dx(r);
        if(mode==4)replclipr(base,0,Rect(2,0,8,8));
        uchar block[41];
        snprint((char*)block,sizeof block,"%11d %11d ",r.max.y,n+1);
        block[24]=128+n-1;
        memset(block+25,compressed?0x44:0x33,n);
        if(compressed){
            if(cloadimage(child,r,block,n+25)!=n+25)sysfatal("compressed: %r");
        }else if(loadimage(child,r,block+25,n)!=n)sysfatal("load: %r");
        sample(base,"loaded");
        if(mode==4)replclipr(base,0,base->r);
        if(nested){ freeimage(child); freescreen(nested); }
        if(cover)freeimage(cover);
        draw(win,win->r,display->white,nil,ZP);
        replclipr(base,0,Rect(2,0,8,8));
        if(originwindow(win,win->r.min,Pt(4,1))<0)sysfatal("move: %r");
        sample(base,compressed?"moved after cload":"moved after load");
        freeimage(win);
        freescreen(s);
        freeimage(base);
    }
}
void hiddenwrites(int clipped) {
    for(int mode=0;mode<4;mode++){
        Image *base=allocimage(display,Rect(0,0,8,8),XRGB32,0,0x555555ff);
        Screen *s=allocscreen(base,display->black,0);
        Image *win=allocwindow(s,Rect(1,1,5,6),Refbackup,DWhite);
        if(originwindow(win,win->r.min,Pt(0,1))<0)sysfatal("offset: %r");
        Image *cover=allocwindow(s,Rect(0,1,1,6),Refbackup,DWhite);
        // Only the hidden first column should change the saved image.
        draw(win,win->r,display->black,nil,ZP);
        sample(base,"hidden draw");
        if(clipped)replclipr(base,0,Rect(2,0,8,8));
        if(mode==1)bottomwindow(cover);
        if(mode==2)topwindow(win);
        if(mode==3 && originwindow(cover,cover->r.min,Pt(6,1))<0)sysfatal("cover move: %r");
        freeimage(cover);
        sample(base,"after uncover");
        if(clipped)replclipr(base,0,base->r);
        draw(win,win->r,display->white,nil,ZP);
        replclipr(base,0,Rect(2,0,8,8));
        if(originwindow(win,win->r.min,Pt(4,1))<0)sysfatal("move: %r");
        sample(base,"hidden saved");
        freeimage(win);
        freescreen(s);
        freeimage(base);
    }
}
void packedloads(int compressed) {
    // Aligned and offset windows, covered backing and refresh windows,
    // then an aligned child whose parent has a one-pixel offset.
    ulong chan[]={GREY1,GREY2,GREY4};
    for(int c=0;c<3;c++)for(int mode=0;mode<6;mode++){
        Image *base=allocimage(display,Rect(0,0,16,4),chan[c],0,DBlack);
        Screen *s=allocscreen(base,display->black,0);
        // allocwindow always requests the display channel.
        Image *win=_allocimage(nil,display,Rect(0,0,8,4),chan[c],0,DBlack,s->id,(mode==3 || mode==4)?Refnone:Refbackup);
        if(!win)sysfatal("packed window: %r");
        if(mode!=0 && mode!=4 && originwindow(win,ZP,Pt(1,0))<0)sysfatal("packed origin: %r");
        Image *cover=mode>=2 && mode<=4?_allocimage(nil,display,Rect(6,0,8,4),chan[c],0,DBlack,s->id,Refbackup):nil;
        if(mode>=2 && mode<=4 && !cover)sysfatal("packed cover: %r");
        Screen *nested=mode==5?allocscreen(win,display->black,0):nil;
        if(mode==5 && !nested)sysfatal("nested screen: %r");
        Image *dst=nested?_allocimage(nil,display,win->r,chan[c],0,DBlack,nested->id,Refbackup):win;
        if(!dst)sysfatal("nested: %r");
        replclipr(win,0,Rect(2,0,6,4));
        if(nested)replclipr(dst,0,Rect(0,0,1,4));
        Rectangle r=Rect(0,1,8,2);
        uchar block[29],row[8];
        int n=bytesperline(r,win->depth);
        snprint((char*)block,sizeof block,"%11d %11d ",r.max.y,n+1);
        block[24]=128+n-1;
        memset(block+25,0xff,n);
        if(compressed){
            if(cloadimage(dst,r,block,n+25)!=n+25)sysfatal("packed compressed: %r");
        }else if(loadimage(dst,r,block+25,n)!=n)sysfatal("packed load: %r");
        if(cover)freeimage(cover);
        n=unloadimage(base,Rect(0,1,16,2),row,sizeof row);
        if(n!=2*win->depth)sysfatal("packed read: %r");
        print("packed %d %d %d",compressed,c,mode);
        for(int x=0;x<n;x++)print(" %.2ux",row[x]);
        print("\n");
        if(nested){ freeimage(dst); freescreen(nested); }
        freeimage(win);
        freescreen(s);
        freeimage(base);
    }
}
void packededges(int compressed) {
    ulong chan[]={GREY1,GREY2,GREY4};
    for(int c=0;c<3;c++)for(int mode=0;mode<9;mode++){
        Image *base=allocimage(display,Rect(0,0,16,4),chan[c],0,DWhite);
        Screen *s=allocscreen(base,display->black,0);
        Image *win=_allocimage(nil,display,Rect(1,0,7,4),chan[c],0,DBlack,s->id,Refbackup);
        if(!win)sysfatal("edge window: %r");
        if(mode==1 && originwindow(win,win->r.min,Pt(9,0))<0)sysfatal("edge origin: %r");
        int covered=mode==2 || mode>=5;
        Image *cover=covered?_allocimage(nil,display,mode>=7?Rect(1,1,2,2):Rect(4,2,5,4),chan[c],0,DBlack,s->id,Refbackup):nil;
        if(covered && !cover)sysfatal("edge cover: %r");
        Image *adjacent=mode==3?_allocimage(nil,display,Rect(0,0,1,4),chan[c],0,DWhite,s->id,Refbackup):nil;
        Screen *nested=(mode==4 || mode==6 || mode==8)?allocscreen(win,display->black,0):nil;
        Image *child=nested?_allocimage(nil,display,win->r,chan[c],0,DBlack,nested->id,Refbackup):win;
        if((mode==3 && !adjacent)||((mode==4 || mode==6 || mode==8) && !nested)||!child)sysfatal("edge peer: %r");
        // A partial read of an obscured window retains saved edge bits.
        Rectangle r=mode>=5?Rect(2,1,6,2):Rect(1,1,7,2);
        if(mode>=5)draw(child,child->r,display->white,nil,ZP);
        uchar block[29],row[8];
        int n=bytesperline(r,win->depth);
        print("edge %d %d %d",compressed,c,mode);
        if(unloadimage(child,r,row,n)!=n)sysfatal("edge initial: %r");
        for(int x=0;x<n;x++)print(" %.2ux",row[x]);
        snprint((char*)block,sizeof block,"%11d %11d ",r.max.y,n+1);
        block[24]=128+n-1;
        memset(block+25,mode>=7?0:0x55,n);
        if(compressed){
            if(cloadimage(child,r,block,n+25)!=n+25)sysfatal("edge compressed: %r");
        }else if(loadimage(child,r,block+25,n)!=n)sysfatal("edge load: %r");
        if(unloadimage(child,r,row,n)!=n)sysfatal("edge read: %r");
        for(int x=0;x<n;x++)print(" %.2ux",row[x]);
        n=unloadimage(base,Rect(0,1,16,2),row,sizeof row);
        if(n!=2*win->depth)sysfatal("edge base: %r");
        for(int x=0;x<n;x++)print(" %.2ux",row[x]);
        print("\n");
        if(cover)freeimage(cover);
        if(mode>=7){
            if(unloadimage(base,Rect(0,1,16,2),row,sizeof row)!=n)sysfatal("uncover: %r");
            print("uncovered %d\n",row[0]);
        }
        if(mode==0 && !compressed){
            if(originwindow(win,Pt(-15,0),Pt(1,0))<0)sysfatal("negative edge: %r");
            int len=unloadimage(win,Rect(-15,1,-9,2),row,sizeof row);
            if(len<=0)sysfatal("negative unload: %r");
            print("negative aligned %d %d\n",len,row[0]);
        }
        if(adjacent)freeimage(adjacent);
        if(nested){freeimage(child); freescreen(nested);}
        freeimage(win);
        freescreen(s);
        freeimage(base);
    }
}
void packedcopy(void) {
    // Each group varies the window offset and mask clip. Compare a
    // plain read, masked self-copies, and a replicated mask.
    ulong chan[]={GREY1,GREY2,GREY4};
    for(int c=0;c<3;c++)for(int mode=0;mode<16;mode++){
        Image *base=allocimage(display,Rect(0,0,16,4),chan[c],0,DWhite);
        Screen *s=allocscreen(base,display->black,0);
        Image *win=_allocimage(nil,display,Rect(1,0,9,4),chan[c],0,DBlack,s->id,Refbackup);
        if(!win)sysfatal("copy window: %r");
        if((mode&1) && originwindow(win,win->r.min,Pt(2,0))<0)sysfatal("copy origin: %r");
        Image *cover=_allocimage(nil,display,Rect(5,1,7,3),chan[c],0,DBlack,s->id,Refbackup);
        if(!cover)sysfatal("copy cover: %r");
        Image *dst=allocimage(display,base->r,chan[c],0,DBlack);
        Image *mask=allocimage(display,base->r,GREY1,0,DWhite);
        draw(win,win->r,display->white,nil,ZP);
        replclipr(base,0,Rect(4,0,8,4));
        draw(win,Rect(2,1,4,2),display->black,nil,ZP);
        replclipr(win,0,Rect(2,0,8,4));
        draw(mask,Rect(3,1,4,3),display->black,nil,ZP);
        if(mode&2)replclipr(mask,0,Rect(3,1,6,3));
        if(mode>=12){
            replclipr(mask,1,Rect(mode&2?17:1,1,23,3));
            gendraw(dst,Rect(2,1,10,2),win,Pt(1,1),mask,Pt(17,1));
        }else{
            if(mode>=8)gendraw(win,Rect(2,1,7,4),win,Pt(3,0),mask,Pt(2,1));
            else if(mode&4)gendraw(win,Rect(2,1,8,2),win,Pt(1,1),mask,Pt(1,1));
            draw(dst,Rect(2,1,10,2),win,nil,Pt(1,1));
        }
        uchar row[8];
        int n=unloadimage(dst,Rect(0,1,16,2),row,sizeof row);
        if(n!=2*win->depth)sysfatal("copy read: %r");
        print("packed copy %d %d",c,mode);
        for(int x=0;x<n;x++)print(" %.2ux",row[x]);
        print("\n");
        freeimage(mask);
        freeimage(dst);
        freeimage(cover);
        freeimage(win);
        freescreen(s);
        freeimage(base);
    }
}
void layerinputs(int nested,int covered) {
    int fd=open("src/font/lucm/latin1.9",OREAD);
    Subfont *subfont=readsubfont(display,nil,fd,0);
    if(!subfont)sysfatal("layer subfont: %r");
    close(fd);
    Font *f=mkfont(subfont,0);
    if(!f)sysfatal("layer font: %r");
    for(int mode=0;mode<72;mode++){
        Image *base=allocimage(display,Rect(0,0,16,4),GREY1,0,DBlack);
        Screen *s=allocscreen(base,display->black,0);
        Image *win=_allocimage(nil,display,Rect(1,0,9,4),GREY1,0,DBlack,s->id,Refbackup);
        if(!win)sysfatal("mask window: %r");
        if((mode&1) && originwindow(win,win->r.min,Pt(2,0))<0)sysfatal("mask offset: %r");
        Image *cover=covered?_allocimage(nil,display,Rect(5,2,6,4),GREY1,0,DBlack,s->id,Refbackup):nil;
        if(covered && !cover)sysfatal("mask cover: %r");
        Image *parent=win;
        Screen *sub=nil;
        if(nested){
            sub=allocscreen(parent,display->black,0);
            if(!sub)sysfatal("mask child screen: %r");
            win=_allocimage(nil,display,win->r,GREY1,0,DBlack,sub->id,Refbackup);
            if(!win)sysfatal("mask child: %r");
            replclipr(parent,0,Rect(3,0,8,4));
        }
        Image *dst=allocimage(display,base->r,GREY1,0,DBlack);
        Image *mask=allocimage(display,Rect(0,0,4,1),GREY1,1,DWhite);
        draw(win,Rect(1,0,6,4),display->white,nil,ZP);
        replclipr(win,0,Rect(2,0,8,4));
        replclipr(base,0,Rect(4,0,8,4));
        replclipr(mask,1,Rect(mode&2?5:0,0,12,1));
        if(mode<4)
            gendraw(dst,Rect(2,1,10,2),win,Pt(1,1),mask,Pt(5,0));
        else{
            if(mode<8)gendraw(win,Rect(1,1,9,2),display->black,ZP,mask,Pt(5,0));
            else if(mode<12)gendraw(win,Rect(2,1,9,2),win,Pt(1,1),mask,Pt(5,0));
            else{
                // Exercise the same clips with a repeated source and
                // opaque, non-repeating, and independently tiled masks.
                Image *tile=allocimage(display,Rect(0,0,4,1),GREY1,1,DBlack);
                Image *plain=allocimage(display,base->r,GREY1,0,DWhite);
                replclipr(tile,1,Rect(mode&2?5:0,0,12,1));
                Image *stencil=mode<16?nil:mode<20?plain:mask;
                if(mode<24)gendraw(win,Rect(1,1,9,2),tile,Pt(5,0),stencil,Pt(1,0));
                else if(mode>=52){
                    Point p=Pt(1,-4), tsp=Pt(5,0);
                    replclipr(tile,1,Rect(mode&2?5:0,0,20,20));
                    if(mode<56)string(win,p,tile,tsp,f,"A");
                    else if(mode<60)stringbg(win,p,display->black,ZP,f,"A",tile,tsp);
                    else if(mode>=68){
                        replclipr(mask,1,Rect(0,0,20,20));
                        stringbg(win,p,tile,tsp,f,"AB",mask,Pt(1,0));
                    }else{
                        Rectangle clip=Rect(4,0,7,4);
                        if(mode<64)_string(win,p,tile,tsp,f,"A",nil,1,clip,nil,ZP,SoverD);
                        else _string(win,p,display->black,ZP,f,"A",nil,1,clip,tile,tsp,SoverD);
                    }
                }else if(mode>=32){
                    Point center=Pt(5,1), origin=Pt(9,0);
                    if(mode<36)fillellipse(win,center,4,1,tile,origin);
                    else if(mode<40)ellipse(win,center,4,1,0,tile,origin);
                    else if(mode<44)fillarc(win,center,4,1,tile,origin,45,260);
                    else if(mode<48)arc(win,center,4,1,0,tile,origin,45,260);
                    else ellipse(win,center,4,1,1,tile,origin);
                }else{
                    Point pts[]={{1,1},{9,1},{9,2},{1,2}};
                    if(mode>=28){
                        pts[0]=Pt(1,0);
                        pts[1]=Pt(9,0);
                        pts[2]=Pt(7,3);
                        pts[3]=Pt(4,3);
                        replclipr(tile,1,Rect(mode&2?5:0,0,12,4));
                    }
                    fillpoly(win,pts,4,1,tile,Pt(5,0));
                }
                freeimage(plain);
                freeimage(tile);
            }
            draw(dst,dst->r,base,nil,ZP);
        }
        uchar row[2];
        if(unloadimage(dst,Rect(0,1,16,2),row,sizeof row)!=2)sysfatal("mask read: %r");
        print("layer inputs %d %d %d %.2ux %.2ux\n",nested,covered,mode,row[0],row[1]);
        if(mode>=60 && mode<68){
            // The request's narrower clip must not persist after the draw.
            draw(win,Rect(3,1,4,2),display->black,nil,ZP);
            draw(win,Rect(7,1,8,2),display->white,nil,ZP);
            if(unloadimage(base,Rect(0,1,16,2),row,sizeof row)!=2)sysfatal("text clip: %r");
            print("text clip restored %.2ux %.2ux\n",row[0],row[1]);
        }
        freeimage(mask);
        freeimage(dst);
        freeimage(win);
        if(nested){ freescreen(sub); freeimage(parent); }
        if(cover)freeimage(cover);
        freescreen(s);
        freeimage(base);
    }
    freefont(f);
}
void clippedbase(void) {
    Image *base,*a,*b;
    Screen *first,*second;
    base=allocimage(display,Rect(0,0,8,8),XRGB32,0,0x111111ff);
    first=allocscreen(base,display->black,0);
    second=allocscreen(base,display->white,0);
    if(!first || !second)sysfatal("clip screens: %r");
    a=allocwindow(first,base->r,Refbackup,0x414141ff);
    draw(a,Rect(0,3,2,4),display->white,nil,ZP);
    replclipr(base,0,Rect(2,0,6,8));
    sample(base,"narrow");
    draw(a,a->r,display->black,nil,ZP);
    sample(base,"narrow draw");
    sample(a,"narrow read");
    {
        Image *snapshot=allocimage(display,base->r,XRGB32,0,0x777777ff);
        uchar data[32];
        draw(snapshot,snapshot->r,a,nil,ZP);
        sample(snapshot,"narrow copy");
        freeimage(snapshot);
        memset(data,0x66,sizeof data);
        if(loadimage(a,Rect(0,3,8,4),data,sizeof data)!=sizeof data)sysfatal("clip load: %r");
        sample(base,"narrow load");
    }
    b=allocwindow(second,base->r,Refbackup,0x515151ff);
    sample(base,"narrow allocation");
    sample(b,"narrow new read");
    replclipr(base,0,base->r);
    sample(base,"expanded");
    sample(a,"expanded first");
    sample(b,"expanded second");
    replclipr(base,0,Rect(1,0,4,8));
    freeimage(b);
    sample(base,"narrow delete");
    replclipr(base,0,base->r);
    sample(base,"expanded after delete");
    {
        Screen *child=allocscreen(a,display->white,0);
        Image *inner=allocwindow(child,a->r,Refbackup,0x414141ff);
        uchar data[32];
        replclipr(base,0,Rect(2,0,6,8));
        memset(data,0x22,sizeof data);
        if(loadimage(inner,Rect(0,3,8,4),data,sizeof data)!=sizeof data)sysfatal("nested clip load: %r");
        sample(base,"narrow nested load");
        freeimage(inner);
        freescreen(child);
    }
    freeimage(a);
    freescreen(first);
    freescreen(second);
    freeimage(base);
}
void sharedbase(void) {
    Image *base,*a,*b,*cover,*reuse;
    Screen *first,*second;
    int old,last;
    base=allocimage(display,Rect(0,0,8,8),XRGB32,0,DBlack);
    first=allocscreen(base,display->black,0);
    second=allocscreen(base,display->white,0);
    if(!first || !second)sysfatal("two screens on one image: %r");
    a=allocwindow(first,base->r,Refbackup,0x414141ff);
    b=allocwindow(second,Rect(3,0,8,8),Refbackup,0x515151ff);
    if(!a || !b)sysfatal("shared windows: %r");
    sample(base,"shared overlap");
    sample(a,"shared first window");
    draw(a,Rect(3,3,4,4),display->white,nil,ZP);
    sample(base,"shared first write");
    draw(b,Rect(4,3,5,4),display->black,nil,ZP);
    sample(a,"shared second write");
    cover=allocwindow(first,Rect(3,0,5,8),Refbackup,0x616161ff);
    if(!cover)sysfatal("shared cover: %r");
    draw(b,Rect(3,3,4,4),display->black,nil,ZP);
    sample(base,"shared visible");
    sample(a,"shared covered");
    freeimage(cover);
    sample(base,"shared revealed");
    freeimage(a);
    freescreen(first);
    sample(base,"shared first released");
    old=base->id;
    last=display->imageid;
    freeimage(base);
    display->imageid=old-1;
    reuse=allocimage(display,Rect(0,0,8,8),XRGB32,0,0x999999ff);
    if(!reuse || reuse->id!=old)sysfatal("shared base reuse: %r");
    display->imageid=last;
    draw(b,b->r,display->white,nil,ZP);
    draw(reuse,b->r,b,nil,b->r.min);
    sample(reuse,"shared retained");
    freescreen(second);
    freeimage(b);
    sample(reuse,"shared recycled");
    freeimage(reuse);
}
void freescreenbase(void) {
    int outerid;
    Image *base,*outer,*inner;
    Screen *parent,*child;
    base=allocimage(display,Rect(0,0,8,8),XRGB32,0,DBlack);
    parent=allocscreen(base,display->black,0);
    outer=allocwindow(parent,Rect(1,1,7,7),Refbackup,DWhite);
    if(!outer)sysfatal("outer: %r");
    child=allocscreen(outer,display->white,0);
    if(!child)sysfatal("child: %r");
    outerid=outer->id;
    if(freeimage(outer)<0)sysfatal("free outer: %r");
    sample(base,"outer retained");
    /* Reuse the released ID for the child window itself. */
    display->imageid=outerid-1;
    inner=allocwindow(child,Rect(2,2,6,6),Refbackup,DBlack);
    if(!inner || inner->id!=outerid)sysfatal("inner: %r");
    sample(base,"inner allocated");
    if(freescreen(child)<0)sysfatal("free child: %r");
    draw(inner,Rect(2,2,4,6),display->white,nil,ZP);
    sample(base,"inner drawn");
    if(freeimage(inner)<0)sysfatal("free inner: %r");
    sample(base,"outer gone");
    if(freeimage(base)<0)sysfatal("free base: %r");
    outer=allocwindow(parent,Rect(0,0,8,8),Refbackup,DWhite);
    if(!outer)sysfatal("window after base release: %r");
    sample(outer,"detached window");
    if(freescreen(parent)<0 || freeimage(outer)<0)sysfatal("free parent: %r");
}
void moveparent(void) {
    Image *base,*outer,*inner;
    Screen *parent,*child;
    base=allocimage(display,Rect(0,0,8,8),XRGB32,0,DBlack);
    parent=allocscreen(base,display->black,0);
    outer=allocwindow(parent,Rect(0,1,6,7),Refbackup,DWhite);
    if(!outer)sysfatal("outer: %r");
    child=allocscreen(outer,display->white,0);
    inner=allocwindow(child,Rect(1,2,4,5),Refbackup,DBlack);
    if(!inner)sysfatal("inner: %r");
    sample(base,"nested initial");
    if(originwindow(outer,Pt(0,1),Pt(2,1))<0)sysfatal("physical: %r");
    sample(base,"nested physical");
    draw(inner,Rect(1,2,3,5),display->white,nil,ZP);
    sample(base,"nested redraw");
    if(originwindow(outer,Pt(1,1),Pt(2,1))<0)sysfatal("logical: %r");
    sample(base,"nested logical");
    draw(inner,inner->r,display->black,nil,ZP);
    sample(base,"nested redraw logical");
    if(originwindow(outer,Pt(-1,1),Pt(0,1))<0)sysfatal("both: %r");
    sample(base,"nested both");
    draw(inner,inner->r,display->white,nil,ZP);
    sample(base,"nested redraw both");
    freeimage(inner);
    sample(base,"nested delete");
    freescreen(child);
    freeimage(outer);
    freescreen(parent);
    freeimage(base);
}
void attachscreen(void) {
    Image *base,*bottom,*top;
    Screen *s,*other;
    int pub,id;
    for(pub=0;pub<=1;pub++){
        base=allocimage(display,Rect(0,0,8,8),XRGB32,0,DBlack);
        s=allocscreen(base,display->black,pub);
        if(!s)sysfatal("screen: %r");
        id=s->id;
        print("bad channel %d\n",publicscreen(display,id,GREY1)==nil);
        other=publicscreen(display,id,base->chan);
        if(!other)sysfatal("second attachment: %r");
        if(freescreen(s)<0)sysfatal("release first: %r");
        bottom=allocwindow(other,Rect(1,1,7,7),Refbackup,DWhite);
        if(!bottom)sysfatal("bottom: %r");
        if(freescreen(other)<0)sysfatal("release second: %r");
        sample(base,"detached");
        s=publicscreen(display,id,base->chan);
        if(!s)sysfatal("reattach: %r");
        top=allocwindow(s,Rect(3,2,5,6),Refbackup,DBlack);
        if(!top)sysfatal("top: %r");
        sample(base,"attached again");
        freeimage(top);
        freeimage(bottom);
        freescreen(s);
        print("closed %d\n",publicscreen(display,id,base->chan)==nil);
        freeimage(base);
    }
}
void sharedimages(void) {
    Image *base,*alias,*copy,*tile;
    Rectangle r=Rect(0,0,8,8);
    base=allocimage(display,r,XRGB32,0,DBlack);
    if(!nameimage(base,"source",1))sysfatal("name: %r");
    print("duplicate %d\n",nameimage(base,"source",1));
    alias=namedimage(display,"source");
    if(!alias)sysfatal("attach: %r");
    print("shared %d %d %d %d\n",alias->chan==XRGB32,alias->repl,eqrect(alias->r,r),eqrect(alias->clipr,r));
    print("rename alias %d\n",nameimage(alias,"other",1));
    draw(alias,Rect(2,2,6,6),display->white,nil,ZP);
    sample(base,"alias writes");
    if(freeimage(base)<0)sysfatal("owner: %r");
    copy=namedimage(display,"source");
    if(!copy)sysfatal("reattach: %r");
    freeimage(alias);
    sample(copy,"owner freed");
    freeimage(copy);
    print("last alias freed %d\n",namedimage(display,"source")==nil);
    tile=allocimage(display,Rect(-4,-2,3,5),GREY4,1,DWhite);
    replclipr(tile,1,Rect(-7,-8,70,80));
    if(!nameimage(tile,"pattern",1))sysfatal("name tile: %r");
    copy=namedimage(display,"pattern");
    if(!copy)sysfatal("tile attach: %r");
    print("tile %d %d %d %d\n",copy->chan==tile->chan,copy->repl,eqrect(copy->r,tile->r),eqrect(copy->clipr,tile->clipr));
    if(!nameimage(tile,"pattern",0) || !nameimage(tile,"pattern",1))sysfatal("rebind: %r");
    draw(copy,copy->r,display->black,nil,ZP);
    print("stale %d\n",flushimage(display,0)<0);
    freeimage(copy);
    freeimage(tile);
    {
        Screen *s;
        Image *window;
        base=allocimage(display,r,XRGB32,0,DBlack);
        if(!nameimage(base,"scene",1))sysfatal("scene name: %r");
        s=allocscreen(base,display->black,0);
        freeimage(base);
        copy=namedimage(display,"scene");
        if(!copy)sysfatal("retained scene: %r");
        window=allocwindow(s,Rect(1,1,5,5),Refbackup,DWhite);
        if(!nameimage(window,"window",1))sysfatal("window name: %r");
        alias=namedimage(display,"window");
        if(!alias)sysfatal("window attach: %r");
        Image *dst=allocimage(display,r,XRGB32,0,0x555555ff);
        draw(dst,window->r,display->white,window,window->r.min);
        sample(dst,"window mask");
        freeimage(window);
        draw(dst,alias->r,display->black,alias,alias->r.min);
        sample(dst,"retained alias mask");
        drawop(dst,alias->r,display->white,alias,alias->r.min,D);
        draw(dst,Rect(2,2,4,4),display->white,display->opaque,ZP);
        sample(dst,"ordinary mask after window mask");
        freeimage(dst);
        draw(alias,Rect(2,2,4,4),display->black,nil,ZP);
        sample(copy,"named window");
        freeimage(alias);
        sample(copy,"last window attachment");
        freeimage(copy);
        freescreen(s);
        print("scene freed %d\n",namedimage(display,"scene")==nil);
    }
}
void stalescreens(void) {
    Image *base,*tile,*owner,*alias,*outer,*inner,*fresh;
    Screen *s,*nested;
    int fill;
    for(fill=0;fill<=1;fill++){
        base=allocimage(display,Rect(0,0,8,8),XRGB32,0,DBlack);
        tile=allocimage(display,Rect(0,0,1,1),XRGB32,1,DBlack);
        owner=fill?tile:base;
        if(!nameimage(owner,"screenpart",1))sysfatal("publish: %r");
        alias=namedimage(display,"screenpart");
        if(!alias)sysfatal("attach: %r");
        s=allocscreen(fill?base:alias,fill?alias:tile,0);
        outer=allocwindow(s,Rect(1,1,7,7),Refbackup,DWhite);
        if(!outer)sysfatal("outer: %r");
        nested=allocscreen(outer,display->white,0);
        inner=allocwindow(nested,Rect(2,2,6,6),Refbackup,DBlack);
        if(!inner)sysfatal("inner: %r");
        freeimage(alias);
        draw(inner,Rect(2,2,4,6),display->white,nil,ZP);
        if(flushimage(display,0)<0)sysfatal("valid window: %r");
        sample(base,"alias released");
        if(!nameimage(owner,"screenpart",0) || !nameimage(owner,"screenpart",1))
            sysfatal("replace: %r");
        fresh=namedimage(display,"screenpart");
        if(!fresh)sysfatal("fresh: %r");
        draw(inner,inner->r,display->white,nil,ZP);
        print("inner invalid %d\n",flushimage(display,0)<0);
        draw(outer,outer->r,display->black,nil,ZP);
        print("outer invalid %d\n",flushimage(display,0)<0);
        sample(base,"after stale writes");
        freeimage(inner);
        freescreen(nested);
        freeimage(outer);
        freescreen(s);
        sample(base,"after stale frees");
        freeimage(fresh);
        freeimage(tile);
        freeimage(base);
    }
}
void drawreplies(void) {
    Image *base,*tile,*alias;
    uchar buf[256],cmd[32];
    int n,id;
    Rectangle r=Rect(0,0,8,8);
    base=allocimage(display,r,XRGB32,0,DBlack);
    tile=allocimage(display,Rect(0,0,1,1),XRGB32,0,DWhite);
    if(!tile || !base)sysfatal("alloc: %r");
    replclipr(tile,1,r);
    replclipr(tile,0,Rect(1,1,6,6));
    draw(base,r,tile,nil,ZP);
    sample(base,"replication after c");
    if(!nameimage(tile,"dot",1))sysfatal("publish: %r");
    alias=namedimage(display,"dot");
    if(!alias)sysfatal("alias: %r");
    print("replicated %d %d\n",alias->repl,eqrect(alias->clipr,Rect(1,1,6,6)));
    freeimage(alias);
    cmd[0]='n';
    id=++display->imageid;
    BPLONG(cmd+1,id);
    memmove(cmd+5,"\003dotIq\001d",8);
    if(_displaywrdraw(display,cmd,13)<0)sysfatal("I q: %r");
    print("I q %d\n",_displayrddraw(display,buf,sizeof buf));
    cmd[0]='f';
    if(_displaywrdraw(display,cmd,5)<0)sysfatal("free: %r");
    memset(cmd,0,sizeof cmd);
    memmove(cmd,"q\001dr",4);
    BPLONG(cmd+4,base->id);
    BPLONG(cmd+16,1);
    BPLONG(cmd+20,1);
    if(_displaywrdraw(display,cmd,24)<0)sysfatal("q r: %r");
    print("q r %d\n",_displayrddraw(display,buf,sizeof buf));
    memmove(cmd+24,"q\002dd",4);
    if(_displaywrdraw(display,cmd+3,25)<0)sysfatal("r q: %r");
    n=_displayrddraw(display,buf,12);
    print("short read %d\n",n);
    print("retry %d\n",_displayrddraw(display,buf,sizeof buf));
    print("empty %d\n",_displayrddraw(display,buf,sizeof buf));
    if(_displaywrdraw(display,"q\000",2)<0)sysfatal("empty query: %r");
    print("zero %d\n",_displayrddraw(display,buf,sizeof buf));
    freeimage(tile);
    freeimage(base);
}
void descriptors(void) {
    char data[100]="010\n0x9\t0101 0x42 -01\n9x15.0000 67 0x10ffff 123.1\n\0ignored";
    char bad[][100]={"8 0 0 1 a", "32768 1 0 1 a", "8 7", "8 7 0 1\n", "8 7 1 0 a",
                     "8 7 +1 2 a", "8 7 0 0x110000 a", "8 7 #comment\n0 1 a"};
    Font *f=buildfont(nil,data,"probe.font");
    if(!f || f->height!=8 || f->ascent!=9 || f->nsub!=2 ||
       f->sub[0]->min!=65 || f->sub[0]->max!=66 || f->sub[0]->offset!=-1 ||
       strcmp(f->sub[0]->name,"9x15.0000") || f->sub[1]->max!=0x10ffff ||
       f->sub[1]->offset!=0 || strcmp(f->sub[1]->name,"123.1"))
        sysfatal("buildfont descriptor: %r");
    freefont(f);
    for(int i=0;i<nelem(bad);i++)
        if(buildfont(nil,bad[i],"probe.font"))
            sysfatal("buildfont accepted invalid descriptor %d",i);
}
void rawreads(void) {
    struct { int width, height, bytes, consumed, ok; } cases[]={
        {65469,2,130938,0,0},
        {65437,2,130874,65437,0},
        {65436,2,130873,130872,1},
        {1000,66,65999,65999,0},
    };
    char *path=smprint("%s.raw",getenv("P9_TEST_CURVES"));
    static uchar data[131000];
    for(int i=0;i<nelem(cases);i++){
        int fd=create(path,ORDWR,0600);
        snprint((char*)data,61,"%11s %11d %11d %11d %11d ","k8",0,0,cases[i].width,cases[i].height);
        int n=60+cases[i].bytes;
        if(fd<0 || write(fd,data,n)!=n || seek(fd,0,0)!=0)sysfatal("raw fixture: %r");
        int id=display->imageid;
        Image *im=readimage(display,fd,0);
        if((im!=nil)!=cases[i].ok || seek(fd,0,1)!=60+cases[i].consumed || display->imageid!=id+1)
            sysfatal("raw read width %d offset %lld id %d: %r",cases[i].width,seek(fd,0,1),display->imageid-id);
        freeimage(im);
        close(fd);
    }
    free(path);
    int p[2];
    char packed[]="         k1          -3           0           6           1 \000\000";
    if(pipe(p)<0 || write(p[1],packed,sizeof packed-1)!=sizeof packed-1)sysfatal("raw packed fixture: %r");
    close(p[1]);
    Image *im=readimage(display,p[0],0);
    close(p[0]);
    uchar row[2];
    if(!im || unloadimage(im,im->r,row,2)!=2 || row[0]!=248 || row[1]!=3)
        sysfatal("raw packed edges: %r");
    freeimage(im);
}
void packedfiles(void) {
    char *path=smprint("%s.packed",getenv("P9_TEST_CURVES"));
    int fd=create(path,OWRITE,0600);
    free(path);
    if(fd<0)sysfatal("packed output: %r");
    u32int chans[]={GREY1,GREY2,GREY4};
    for(int i=0;i<nelem(chans);i++){
        for(int j=0;j<2;j++){
            Image *im=allocimage(display,j ? Rect(-15,1,-11,5) : Rect(-3,-1,5,3),chans[i],0,DWhite);
            if(!im || writeimage(fd,im,0)<0)sysfatal("packed file: %r");
            freeimage(im);
        }
    }
    close(fd);
}
void packedtransfer(void) {
    Image *im=allocimage(display,Rect(-8,-1,8,1),GREY1,0,DWhite);
    Rectangle r=Rect(-3,-1,6,1);
    uchar in[]={0,0,1,128,33}, out[]={1,2,3,4,5};
    uchar want[]={248,3,249,131,5};
    if(!im || loadimage(im,r,in,3)!=-1 || unloadimage(im,r,out,3)!=-1 ||
       loadimage(im,Rect(-9,0,0,1),in,5)!=-1 || unloadimage(im,Rect(0,0,9,1),out,5)!=-1 ||
       loadimage(im,Rect(0,0,8,0),in,5)!=0 || unloadimage(im,Rect(0,0,8,0),out,5)!=0 ||
       loadimage(im,r,in,5)!=4 || unloadimage(im,r,out,5)!=4 || memcmp(out,want,5))
        sysfatal("packed transfer %ux %ux %ux %ux: %r",out[0],out[1],out[2],out[3]);
    freeimage(im);
    enum { N=997*75 };
    static uchar src[N+1], dst[N+1];
    for(int i=0;i<N;i++)src[i]=i*17+i/997;
    dst[N]=99;
    im=allocimage(display,Rect(2,3,999,78),GREY8,0,DBlack);
    if(!im || loadimage(im,im->r,src,N+1)!=N || unloadimage(im,im->r,dst,N+1)!=N ||
       dst[N]!=99 || memcmp(dst,src,N))sysfatal("multi-packet raw transfer: %r");
    freeimage(im);
}
void scaledmetrics(void) {
    char descriptor[]="8 6\n65 67 wrap\n";
    char *spec=smprint("2*%s",getenv("P9_TEST_FONT"));
    Font *f=buildfont(display,descriptor,spec);
    Image *dst=allocimage(display,Rect(0,0,16,6),GREY8,0,DWhite);
    uchar row[16];
    if(!f || !dst || string(dst,Pt(4,0),display->black,ZP,f,"ABC").x!=262 ||
       unloadimage(dst,Rect(0,0,16,1),row,sizeof row)!=sizeof row)
        sysfatal("scaled glyph positions: %r");
    for(int i=0;i<16;i++)
        if(row[i]!=((i==2 || i==3 || i==10 || i==11)?0:255))sysfatal("scaled glyph bearing %d",i);
    char *key=subfontname("wrap",spec,8);
    Subfont *sf=lookupsubfont(display,key);
    if(!sf || sf->info[0].width!=4 || sf->info[1].width!=0 || sf->info[2].width!=254 ||
       sf->info[0].left!=-2 || sf->info[2].left!=2)sysfatal("scaled glyph metrics");
    freesubfont(sf);
    free(key);
    free(spec);
    freeimage(dst);
    freefont(f);
}
void sharedascent(void) {
    char descriptor[]="12 5\n65 66 65 4x6.0000\n";
    char *key="2*src/font/fixed/4x6.0000";
    Subfont *sf=_getsubfont(display,key);
    Font *f=buildfont(display,descriptor,"2*src/font/fixed/probe.font");
    if(!sf || !f || sf->ascent!=8)sysfatal("shared ascent setup");
    Fontchar before=sf->info['A'], end=sf->info[sf->n];
    draw(sf->bits,sf->bits->r,display->white,nil,ZP);
    draw(sf->bits,Rect(0,0,8,3),display->black,nil,ZP);
    if(stringwidth(f,"A")!=8)sysfatal("shared ascent load");
    Subfont *ref=lookupsubfont(display,key);
    if(ref!=sf || ref->ascent!=5 || ref->info['A'].top!=(before.top<3?0:before.top-3) ||
       ref->info['A'].bottom!=before.bottom-3 || ref->info[ref->n].bottom!=end.bottom)
        sysfatal("shared ascent metrics");
    uchar rows[12];
    if(unloadimage(ref->bits,Rect(0,0,8,12),rows,sizeof rows)!=sizeof rows)
        sysfatal("shared ascent read");
    for(int i=0;i<12;i++)
        if(rows[i]!=(i<9?255:0))sysfatal("shared ascent pixel %d",i);
    freesubfont(ref);
    freesubfont(sf);
    freefont(f);
}
void editedsubfont(void) {
    char descriptor[]="12 10\n65 67 65 4x6.0000\n";
    Font *f=buildfont(display,descriptor,"2*src/font/fixed/probe.font");
    if(!f || stringwidth(f,"A")!=8)sysfatal("edited subfont initial cache");
    Subfont *sf=lookupsubfont(display,"2*src/font/fixed/4x6.0000");
    if(!sf)sysfatal("edited subfont lookup");
    draw(sf->bits,sf->bits->r,display->black,nil,ZP);
    sf->info['A'].width=3;
    sf->info['B'].width=5;
    sf->info['C'].width=0;
    freesubfont(sf);
    Image *dst=allocimage(display,Rect(0,0,16,12),GREY8,0,DWhite);
    uchar pixels[16*12];
    if(!dst || string(dst,ZP,display->black,ZP,f,"ABC").x!=13 ||
       unloadimage(dst,dst->r,pixels,sizeof pixels)!=sizeof pixels)sysfatal("edited subfont text");
    int ink=0;
    for(int i=0;i<sizeof pixels;i++){
        if(i%16<8)ink+=pixels[i]!=255;
        else if(pixels[i]!=255)sysfatal("new glyph ignored edit");
    }
    if(!ink)sysfatal("edit changed cached glyph");
    freeimage(dst);
    freefont(f);
}
void directchar(void) {
    char descriptor[]="15 13\n65 65 65 4x6.0000\n66 66 66 8x13.0000\n";
    Font *f=buildfont(display,descriptor,"src/font/fixed/probe.font");
    char *name=nil;
    if(!f || loadchar(f,'Z',f->cache+13,13,0,&name)!=0 || name)
        sysfatal("loadchar missing");
    if(loadchar(f,'A',f->cache+13,13,0,&name)!=-1 || !name ||
       strcmp(name,"src/font/fixed/4x6.0000"))sysfatal("loadchar name");
    Subfont *sf=_getsubfont(display,name);
    name=nil;
    if(!sf || loadchar(f,'A',f->cache+13,13,1,&name)!=-1 || name || f->cacheimage)
        sysfatal("loadchar first flush");
    freesubfont(sf);
    if(loadchar(f,'A',f->cache+13,13,0,&name)!=1 || f->cache[13].value!='A' ||
       f->cache[13].width!=4 || f->cache[13].age)sysfatal("loadchar retry");
    Image *saved=f->cacheimage;
    sf=_getsubfont(display,"src/font/fixed/8x13.0000");
    if(!sf || loadchar(f,'B',f->cache+2,2,1,&name)!=-1 || name ||
       f->cacheimage!=saved || f->cache[13].width!=4)sysfatal("loadchar preserve");
    freesubfont(sf);
    if(loadchar(f,'B',f->cache+2,2,0,&name)!=1 || f->cache[2].value!='B' ||
       f->cache[2].width!=8 || f->cache[13].width)sysfatal("loadchar grow");
    if(loadchar(f,'A',f->cache+13,13,1,&name)!=1 || f->cache[13].width!=4 ||
       f->cache[2].width!=8)sysfatal("loadchar reuse");
    freefont(f);
}
void manualcache(void) {
    char descriptor[]="30 26\n65 65 65 4x6.0000\n233 233 66 8x13.0000\n";
    Font *f=buildfont(display,descriptor,"002*src/font/fixed/test.font");
    char *name, *s="AAé", *start=s;
    ushort slots[3];
    int width;
    if(!f || cachechars(f,&s,nil,slots,3,&width,&name)!=0 || s!=start || width!=0 ||
       !name || strcmp(name,"2*src/font/fixed/4x6.0000") || lookupsubfont(display,name))
        sysfatal("first subfont request: %r");
    Subfont *sf=_getsubfont(display,name);
    if(!sf || cachechars(f,&s,nil,slots,3,&width,&name)!=2 || width!=16 || slots[0]!=slots[1] ||
       s!=start+2 || !name || strcmp(name,"2*src/font/fixed/8x13.0000"))
        sysfatal("partial batch: %r");
    freesubfont(sf);
    agefont(f);
    sf=_getsubfont(display,name);
    if(!sf || cachechars(f,&s,nil,slots,3,&width,&name)!=1 || width!=16 || *s || name)
        sysfatal("retry rune: %r");
    freesubfont(sf);
    agefont(f);
    Rune rs[]={233,65,0}, *r=rs;
    if(cachechars(f,nil,&r,slots,1,&width,&name)!=1 || r!=rs+1 || width!=16 || name)
        sysfatal("limited rune batch");
    f->age=65535;
    agefont(f);
    if(f->age!=16385 || f->cache[slots[0]].age!=1)sysfatal("age rollover");
    freefont(f);
}
void directsubfonts(void) {
    char *key="002*src/font/fixed/4x6.0000";
    Subfont *first=_getsubfont(display,key);
    Subfont *second=_getsubfont(display,key);
    Subfont *ref=lookupsubfont(display,key);
    if(!first || !second || first==second || ref!=first || first->bits==second->bits ||
       strcmp(first->name,key) || first->height!=12 || first->info['A'].width!=8 ||
       lookupsubfont(display,"2*src/font/fixed/4x6.0000"))sysfatal("direct load: %r");
    freesubfont(first);
    freesubfont(ref);
    if(lookupsubfont(display,key) || second->info['B'].width!=8)sysfatal("direct duplicate");
    freesubfont(second);
    first=_getsubfont(display,"*default*");
    second=_getsubfont(display,"*default*");
    if(!first || !second || first==second)sysfatal("direct default");
    freesubfont(second);
    ref=lookupsubfont(display,"*default*");
    if(ref!=first || ref->height!=15 || ref->info['A'].width!=9)sysfatal("direct retention");
    freesubfont(ref);
    freesubfont(first);
}
void subfontpaths(void) {
    int depths[]={-1,0,1,3,4,7,16};
    char *suffix[]={"","",".0",".1",".2",".2",".3"};
    char *spec=smprint("002*%s",getenv("P9_TEST_FONT"));
    char *dir=strdup(spec+4);
    *strrchr(dir,'/')=0;
    for(int i=0;i<nelem(depths);i++){
        char *name=subfontname("choices",spec,depths[i]);
        char *want=smprint("2*%s/choices%s",dir,suffix[i]);
        if(!name || strcmp(name,want))sysfatal("subfontname depth %d",depths[i]);
        free(name);
        free(want);
    }
    char *name=subfontname("*default*",spec,1);
    if(!name || strcmp(name,"2**default*"))sysfatal("default subfontname");
    free(name);
    name=subfontname("/mnt/font/fixture/12/x0000",spec,8);
    if(!name || strcmp(name,"2*/mnt/font/fixture/12/x0000"))sysfatal("virtual subfontname");
    free(name);
    name=subfontname("src/font/lucm/latin1.9","1*face",8);
    if(!name || strcmp(name,"./src/font/lucm/latin1.9"))sysfatal("relative subfontname");
    free(name);
    if(subfontname("no-such-file",spec,8))sysfatal("unexpected subfont");
    free(dir);
    free(spec);
}
void packedheaders(void) {
    Image *bits=allocimage(display,Rect(0,0,8,8),GREY1,0,DBlack);
    char data[36+9*6]={0};
    int sizes[]={35,sizeof data-1,sizeof data};
    if(!bits)sysfatal("packed bitmap: %r");
    snprint(data,sizeof data,"%11s %11s %11s ","010tail","0x10ftail","0377tail");
    data[36+8*6]=8;
    for(int i=0;i<3;i++){
        int fd[2];
        if(pipe(fd)<0 || write(fd[1],data,sizes[i])!=sizes[i])sysfatal("packed fixture: %r");
        close(fd[1]);
        Subfont *sf=readsubfonti(display,nil,fd[0],bits,0);
        close(fd[0]);
        if(i<2){
            if(sf)sysfatal("accepted short subfont");
            continue;
        }
        if(!sf || sf->bits!=bits || sf->n!=8 || sf->height!=15 || sf->ascent!=(char)255 || sf->info[8].x!=8)
            sysfatal("packed metrics: %r");
        freesubfont(sf);
    }
}
void namedsubfonts(void) {
    char *key="src/font/lucm/latin1.9";
    char descriptor[]="15 13\n65 66 65 latin1.9\n";
    int fd=open("src/font/fixed/4x6.0000",OREAD);
    Subfont *first=readsubfont(display,key,fd,0);
    close(fd);
    fd=open("src/font/fixed/8x13.0000",OREAD);
    Subfont *second=readsubfont(display,key,fd,0);
    close(fd);
    if(!first || !second || first==second)sysfatal("named subfonts: %r");
    Subfont *ref=lookupsubfont(display,key);
    if(ref!=first || first->ref!=2 || second->ref!=1)sysfatal("duplicate name");
    freesubfont(first);
    Font *built=buildfont(display,descriptor,"src/font/lucm/test.font");
    if(!built || stringwidth(built,"A")!=4)sysfatal("cache reuse: %r");
    installsubfont("alias",second);
    uninstallsubfont(ref);
    freesubfont(ref);
    ref=lookupsubfont(display,"alias");
    if(ref!=second || lookupsubfont(display,key) || stringwidth(built,"B")!=4)
        sysfatal("replace name");
    freefont(built);
    uninstallsubfont(second);
    if(lookupsubfont(display,"alias"))sysfatal("uninstall");
    installsubfont("last",ref);
    freesubfont(second);
    freesubfont(ref);
    if(lookupsubfont(display,"last"))sysfatal("final uninstall");
    built=openfont(display,"src/font/lucm/latin1.9.font");
    if(!built || stringwidth(built,"A")!=9)sysfatal("named load");
    ref=lookupsubfont(display,key);
    freefont(built);
    if(!ref || ref->info['A'].width!=9)sysfatal("retain file subfont");
    char *twice="2*src/font/lucm/latin1.9";
    installsubfont(twice,ref);
    built=openfont(display,"2*src/font/lucm/latin1.9.font");
    if(!built || stringwidth(built,"A")!=9)sysfatal("installed scale: %r");
    freefont(built);
    freesubfont(ref);
    built=openfont(display,"02*src/font/lucm/latin1.9.font");
    if(!built || stringwidth(built,"A")!=18 || lookupsubfont(display,key) ||
       lookupsubfont(display,"02*src/font/lucm/latin1.9"))
        sysfatal("scaled name: %r");
    ref=lookupsubfont(display,twice);
    freefont(built);
    if(!ref || ref->height!=30 || ref->ascent!=26 || ref->info['A'].width!=18)
        sysfatal("scaled lookup: %r");
    char *file=smprint("%s.scaled",getenv("P9_TEST_CURVES"));
    fd=create(file,OWRITE,0600);
    free(file);
    int n=bytesperline(ref->bits->r,ref->bits->depth)*Dy(ref->bits->r);
    uchar *pixels=malloc(n);
    if(fd<0 || !pixels || writesubfont(fd,ref)<0 ||
       unloadimage(ref->bits,ref->bits->r,pixels,n)!=n || write(fd,pixels,n)!=n)
        sysfatal("scaled subfont dump: %r");
    free(pixels);
    close(fd);
    freesubfont(ref);
}
void defaultsubfonts(void) {
    char *names[]={"*default*","02**default*"};
    char *keys[]={"*default*","2**default*"};
    for(int i=0;i<2;i++){
        int scale=i+1;
        Font *fallback=openfont(display,names[i]);
        if(!fallback || lookupsubfont(display,keys[i]) ||
           stringwidth(fallback,"A")!=9*scale)sysfatal("default load: %r");
        Subfont *retained=lookupsubfont(display,keys[i]);
        freefont(fallback);
        if(!retained || retained->height!=15*scale ||
           retained->info['A'].width!=9*scale)sysfatal("default lookup: %r");
        freesubfont(retained);
        if(lookupsubfont(display,keys[i]))sysfatal("default release");
        int fd=open("src/font/fixed/4x6.0000",OREAD);
        Subfont *override=readsubfont(display,keys[i],fd,0);
        close(fd);
        fallback=openfont(display,names[i]);
        if(!override || !fallback || stringwidth(fallback,"A")!=4)
            sysfatal("default override: %r");
        freesubfont(override);
        if(stringwidth(fallback,"B")!=4)sysfatal("default retention: %r");
        freefont(fallback);
    }
}
void displayformats(void) {
    rawreads();
    packedfiles();
    packedtransfer();
    scaledmetrics();
    sharedascent();
    editedsubfont();
    directchar();
    manualcache();
    directsubfonts();
    subfontpaths();
    packedheaders();
    namedsubfonts();
    defaultsubfonts();
    descriptors();
    char *path=getenv("P9_TEST_VIRTUAL_FONT");
    if(path){
        Font *mixed=openfont(display,path);
        if(!mixed || stringwidth(mixed,"AB")!=23 || mixed->cacheimage->depth!=8)
            sysfatal("local descriptor and fontsrv subfont: %r");
        Image *cache=mixed->cacheimage;
        if(stringwidth(mixed,"ACA")!=32 || stringwidth(mixed,"C")!=9 ||
           stringwidth(mixed,"D")!=9 || stringwidth(mixed,"A")!=14 ||
           mixed->cacheimage!=cache)
            sysfatal("missing virtual subfont fallback: %r");
        freefont(mixed);
    }
    int depth=screen->depth;
    int limits[]={0,1,2,4,8,32}, widths[]={4,5,6,7,8,8};
    for(int i=0; i<nelem(limits); i++){
        screen->depth=limits[i];
        Font *f=openfont(display,getenv("P9_TEST_FONT"));
        if(!f || stringwidth(f,"A")!=widths[i] || stringwidth(f,"B")!=9)
            sysfatal("subfont depth %d: %r",limits[i]);
        if(stringwidth(f,"CCDEFGH")!=36+2*widths[i])
            sysfatal("overlapping range depth %d: %r",limits[i]);
        freefont(f);
    }
    screen->depth=depth;
    // D and I use separate ranges pointing at the same file.
    char *name=smprint("%s.depth",getenv("P9_TEST_FONT"));
    Font *aged=openfont(display,name);
    free(name);
    if(!aged)sysfatal("agefont open: %r");
    aged->age=9999;
    if(stringwidth(aged,"D")!=3 || stringwidth(aged,"I")!=3 ||
       aged->subf[0].f!=aged->subf[1].f)sysfatal("agefont setup: %r");
    Image *cached=aged->cacheimage;
    aged->age=65535;
    if(stringwidth(aged,"D")!=3 || aged->age!=16385 || aged->subf[0].f ||
       !aged->subf[1].f || aged->subf[1].age!=2501)
        sysfatal("agefont first rollover: %r");
    aged->age=65535;
    if(stringwidth(aged,"DI")!=6 || aged->subf[0].f || aged->subf[1].f ||
       aged->cacheimage!=cached)sysfatal("agefont second rollover: %r");
    freefont(aged);
    name=smprint("%s.many",getenv("P9_TEST_FONT"));
    Font *stale=openfont(display,name);
    if(!stale || stringwidth(stale,"AB")!=6 || stale->nsubf!=2)
        sysfatal("loadchar setup: %r");
    stale->age=10002;
    if(stringwidth(stale,"C")!=3 || stale->nsubf!=2 || stale->subf[0].cf->min!='C')
        sysfatal("loadchar eviction: %r");
    freefont(stale);
    Font *recent=openfont(display,name);
    if(!recent || stringwidth(recent,"AB")!=6)sysfatal("loadchar recent: %r");
    recent->age=10001;
    if(stringwidth(recent,"C")!=3 || recent->nsubf!=6 || recent->subf[0].cf->min!='A')
        sysfatal("loadchar growth: %r");
    freefont(recent);
    Font *many=openfont(display,name);
    free(name);
    char s[2]={0};
    for(int i=0;i<55;i++){
        s[0]='A'+i;
        if(!many || stringwidth(many,s)!=3)sysfatal("loadchar %d: %r",i);
    }
    if(many->nsubf!=54 || many->subf[0].cf->min!='A'+54)
        sysfatal("loadchar limit: %r");
    freefont(many);
    Image *base=allocimage(display,Rect(0,0,8,8),GREY8,0,DBlack);
    Screen *stack=allocscreen(base,display->black,0);
    if(!stack || allocwindow(stack,base->r,Refbackup,DWhite)!=nil)
        sysfatal("expected incompatible window channel: %r");
    freescreen(stack);
    freeimage(base);
}
void fontdpi(void) {
    #define FACE "src/font/lucm/latin1.9.font"
    char *literal[]={"+2*face","1_2*face","0*face"," 3*face","42","*default*"};
    char *base;
    for(int i=0;i<nelem(literal);i++)
        if(parsefontscale(literal[i],&base)!=1 || strcmp(base,literal[i]))
            sysfatal("literal scale: %s",literal[i]);
    if(parsefontscale("001*2*face",&base)!=1 || strcmp(base,"2*face"))
        sysfatal("nested scale");
    Font *large=openfont(nil,"0256*" FACE);
    if(!large || large->scale!=256 || large->height!=15*256 || large->ascent!=13*256)
        sysfatal("large scale: %r");
    freefont(large);
    display->dpi=198;
    Font *scaled=openfont(display,"2*" FACE);
    if(!scaled || scaled->height!=30 || stringwidth(scaled,"AA")!=36)
        sysfatal("scaled low dpi: %r");
    Image *scaledcache=scaled->cacheimage;
    loadhidpi(scaled);
    if(scaled->height!=30 || scaled->cacheimage!=scaledcache)
        sysfatal("scaled cache fallback: %r");
    freefont(scaled);
    Font *f=openfont(display,FACE);
    if(!f || f->height!=15 || stringwidth(f,"AA")!=18)sysfatal("low dpi: %r");
    Image *low=f->cacheimage;
    agefont(f);
    agefont(f);
    int lowage=f->age;
    Cachesubf *lowsubs=f->subf;
    loadhidpi(f);
    if(f->height!=30 || stringwidth(f,"AA")!=36)sysfatal("high dpi: %r");
    Image *high=f->cacheimage;
    int highage=f->age;
    Cachesubf *highsubs=f->subf;
    swapfont(f,&f->hidpi,&f->lodpi);
    if(f->lodpi!=f || f->height!=15 || f->age!=lowage || f->subf!=lowsubs ||
       f->cacheimage!=low || display->lastfont!=f || stringwidth(f,"AA")!=18)
        sysfatal("swap to low DPI: %r");
    swapfont(f,&f->lodpi,&f->hidpi);
    if(f->hidpi!=f || f->height!=30 || f->age!=highage || f->subf!=highsubs ||
       f->cacheimage!=high || display->lastfont!=f || stringwidth(f,"AA")!=36)
        sysfatal("swap to high DPI: %r");
    display->dpi=199;
    char descriptor[]="30 26\n65 65 65 latin1.9\n66 66 66 *default*\n";
    char builtname[]="2*src/font/lucm/memory.font";
    Font *tail=display->lastfont;
    Font *built=buildfont(display,descriptor,builtname);
    memset(descriptor,'!',sizeof descriptor);
    memset(builtname,'!',sizeof builtname);
    if(!built || built->height!=30 || built->ascent!=26 || built->ondisplaylist ||
       display->lastfont!=tail || stringwidth(built,"AB")!=36)
        sysfatal("in-memory font: %r");
    Image *builtcache=built->cacheimage;
    Font *unit=openfont(display,"1*" FACE);
    Font *explicit=openfont(display,"2**default*,3**default*");
    if(!unit || unit->height!=15 || !explicit || explicit->height!=45)
        sysfatal("explicit dpi scale: %r");
    freefont(unit);
    freefont(explicit);
    Font *pair=openfont(display,FACE ",src/font/lucm/unicode.9.font");
    Font *missing=openfont(display,FACE ",src/font/no-such-font");
    Font *doubled=openfont(display,FACE);
    if(!pair || pair->height!=17 || !missing || missing->height!=15 ||
       !doubled || doubled->height!=30)sysfatal("dpi font choice: %r");
    freefont(missing);
    if(getwindow(display,Refbackup)<0 || pair->height!=15 || doubled->height!=15 ||
       f->cacheimage!=low || stringwidth(f,"AA")!=18)sysfatal("dpi reattach: %r");
    if(built->cacheimage!=builtcache || stringwidth(built,"AB")!=36)
        sysfatal("in-memory font reattach: %r");
    freefont(built);
    loadhidpi(f);
    if(f->cacheimage!=high || stringwidth(f,"AA")!=36)sysfatal("dpi cache: %r");
    freefont(doubled);
    freefont(pair);
    freefont(f);
    #undef FACE
}
void clientops(void) {
    int dpi=display->dpi, fd[2];
    char data[]="          0           0         -10          32          -8 "
                "         -9           4 \200A\000\000"
                "         -8           4 \200Z\000\000more";
    uchar pixels[8];
    drawsetdebug(1);
    drawsetdebug(0);
    if(scalesize(nil,5)!=5)sysfatal("nil scale");
    display->dpi=133;
    if(scalesize(display,-5)!=-5)sysfatal("default scale");
    display->dpi=200;
    if(scalesize(display,5)!=8 || scalesize(display,-5)!=-7)sysfatal("scale");
    display->dpi=266;
    if(scalesize(display,5)!=10 || scalesize(display,-5)!=-9)sysfatal("double scale");
    display->dpi=dpi;
    if(pipe(fd)<0 || write(fd[1],data,sizeof data)!=sizeof data)sysfatal("pipe: %r");
    close(fd[1]);
    Image *im=creadimage(display,fd[0],0);
    if(!im || unloadimage(im,im->r,pixels,8)!=8 ||
       memcmp(pixels,"\276\276\276\276\245\245\245\245",8)!=0 ||
       readn(fd[0],pixels,4)!=4 || memcmp(pixels,"more",4)!=0)sysfatal("creadimage: %r");
    freeimage(im);
    close(fd[0]);
}
void curves(void) {
    Point path[] = {{-7,37},{20,58},{38,29},{56,55}};
    Point closed[] = {{72,34},{102,39},{100,60},{62,54},{72,34}};
    uchar tile[] = {0,33,66,99,132,165,198,231};
    uchar pixels[112*64];
    Image *dst=allocimage(display,Rect(0,0,112,64),GREY8,0,DWhite);
    Image *ink=allocimage(display,Rect(0,0,4,2),GREY8,1,DBlack);
    if(!dst || !ink || loadimage(ink,ink->r,tile,sizeof tile)!=sizeof tile)
        sysfatal("curve images: %r");
    if(!bezierop(dst,Pt(2,25),Pt(20,-22),Pt(23,42),Pt(51,3),Enddisc,Enddisc,1,ink,Pt(3,0),S)
    || !fillbezier(dst,Pt(62,24),Pt(69,-5),Pt(106,0),Pt(108,26),-1,ink,ZP)
    || !bezspline(dst,path,4,Enddisc,Enddisc,2,ink,ZP)
    || !fillbezsplineop(dst,closed,5,1,ink,Pt(1,1),S))
        sysfatal("curves: %r");
    int fontfd=open("src/font/lucm/latin1.9",OREAD);
    Subfont *sub=readsubfont(display,nil,fontfd,0);
    if(!sub)sysfatal("readsubfont: %r");
    close(fontfd);
    char text[]="A🚀éj";
    Point size=strsubfontwidth(sub,text);
    Point end=stringsubfont(dst,Pt(40,18),ink,sub,text);
    if(size.x!=27 || size.y!=sub->height || end.x!=67 || end.y!=18)
        sysfatal("subfont size %d,%d end %d,%d",size.x,size.y,end.x,end.y);
    Font *font=mkfont(sub,0x100);
    Rune runes[]={0x1e9,0x141,0x167,0x15a,0};
    if(!font || runestringnwidth(font,runes,3)!=27 || stringnwidth(font,"ǩŁŧŚ",2)!=18)
        sysfatal("limited text width");
    font->age=65535;
    if(stringwidth(font,"AŁ")!=9 || font->age!=16385 || font->subf[0].f!=sub)
        sysfatal("mkfont rollover");
    if(stringwidth(font,"Ś")!=9)sysfatal("mkfont after rollover");
    end=runestringnbg(dst,Pt(3,29),display->black,ZP,font,runes,3,ink,Pt(1,1));
    if(end.x!=30 || end.y!=29)sysfatal("limited rune text");
    end=stringn(dst,Pt(74,28),display->black,ZP,font,"ǩŁŧŚ",2);
    if(end.x!=92 || end.y!=28)sysfatal("limited UTF-8 text");
    Font *bitmap=openfont(display,"src/font/lucm/latin1.9.font");
    if(!bitmap)sysfatal("bitmap font: %r");
    loadhidpi(bitmap);
    string(dst,Pt(76,33),ink,ZP,bitmap,"Wg");
    if(getwindow(display,Refbackup)<0)sysfatal("restore normal DPI: %r");
    string(dst,Pt(2,45),ink,ZP,bitmap,"Wg");
    freefont(bitmap);
    Font *overlap=openfont(display,getenv("P9_TEST_FONT"));
    if(!overlap || string(dst,Pt(25,1),display->black,ZP,overlap,"CCDEFGH").x!=77)
        sysfatal("overlap text: %r");
    freefont(overlap);
    // The apostrophe disappears above the baseline-adjusted cache, but
    // still advances. The descenders in the other font cross the bottom.
    char *top=smprint("%s.top",getenv("P9_TEST_FONT"));
    char *bottom=smprint("%s.bottom",getenv("P9_TEST_FONT"));
    Font *raised=openfont(display,top), *lowered=openfont(display,bottom);
    if(!raised || !lowered ||
       string(dst,Pt(3,18),ink,ZP,raised,"'Agj").x!=39 ||
       string(dst,Pt(74,14),ink,ZP,lowered,"'Agj").x!=110)
        sysfatal("subfont ascent: %r");
    loadhidpi(raised);
    if(string(dst,Pt(3,40),ink,ZP,raised,"'Agj").x!=75)
        sysfatal("scaled subfont ascent: %r");
    freefont(raised);
    freefont(lowered);
    free(top);
    free(bottom);
    char *name=smprint("%s.depth",getenv("P9_TEST_FONT"));
    Font *observer=openfont(display,name);
    if(!observer || stringwidth(observer,"AD")!=6)sysfatal("observer: %r");
    Font *mixed=openfont(display,name);
    // E starts another file of the same depth. Its second use and F
    // hit the cache. G reopens the file used by D.
    char *runs[]={"AAA","ABA","ACA","ADA","DBA","AEA","AEA","AFA","AGA"};
    int depths[]={1,2,4,8,8,8,8,8,8};
    for(int i=0;i<nelem(runs);i++){
        if(!mixed || string(dst,Pt(98,1+4*i),ink,ZP,mixed,runs[i]).x!=107 ||
           mixed->cacheimage->depth!=depths[i] || mixed->width!=3)
            sysfatal("mixed cache depth %d: %r",depths[i]);
    }
    // A read by another font replaces the display-wide cached name.
    Font *peer=openfont(display,name);
    if(!peer || stringwidth(peer,"E")!=3)
        sysfatal("peer subfont: %r");
    string(dst,Pt(98,37),ink,ZP,mixed,"AHA");
    string(dst,Pt(98,41),ink,ZP,mixed,"AIA");
    // I and J resolve to mask8.3. Releasing either font leaves the
    // shared subfont installed until the final reference disappears.
    string(dst,Pt(98,45),ink,ZP,mixed,"AJA");
    if(stringwidth(peer,"J")!=3)sysfatal("shared subfont: %r");
    freefont(peer);
    string(dst,Pt(98,49),ink,ZP,mixed,"AKA");
    freefont(mixed);
    // A final string load stays installed. A width-only load is
    // released when the font that measured it goes away.
    string(dst,Pt(98,53),ink,ZP,observer,"AJA");
    peer=openfont(display,name);
    if(!peer || stringwidth(peer,"E")!=3)sysfatal("measure peer: %r");
    freefont(peer);
    string(dst,Pt(98,57),ink,ZP,observer,"AEA");
    freefont(observer);
    free(name);
    name=smprint("%s.bad",getenv("P9_TEST_FONT"));
    Font *secondary=openfont(display,name);
    if(!secondary)sysfatal("secondary: %r");
    Rune broken[]={'B','C',0};
    Point size2=stringsize(secondary,"ABC");
    if(size2.x!=21 || size2.y!=4 || stringnwidth(secondary,"ABC",2)!=12 ||
       runestringwidth(secondary,broken)!=18 || stringwidth(secondary,"C")!=3)
        sysfatal("secondary metrics %d,%d: %r",size2.x,size2.y);
    if(stringbg(dst,Pt(49,19),ink,ZP,secondary,"ABC",ink,Pt(1,0)).x!=70 ||
       runestring(dst,Pt(50,40),ink,ZP,secondary,broken).x!=68)
        sysfatal("secondary pen: %r");
    // B already chose broken.3. Only the new D range should see broken.0.
    int depth=screen->depth;
    screen->depth=1;
    if(stringwidth(secondary,"B")!=9 || stringwidth(secondary,"D")!=3)
        sysfatal("retry subfont path: %r");
    screen->depth=depth;
    Font *saved=display->defaultfont;
    display->defaultfont=secondary;
    if(string(dst,Pt(20,30),ink,ZP,secondary,"ABC").x!=23)
        sysfatal("unreadable default did not stop at prefix");
    display->defaultfont=saved;
    freefont(secondary);
    free(name);
    if(unloadimage(dst,dst->r,pixels,sizeof pixels)!=sizeof pixels)
        sysfatal("read pixels: %r");
    freefont(font);
    int fd=create(getenv("P9_TEST_CURVES"),OWRITE,0600);
    if(fd<0 || write(fd,pixels,sizeof pixels)!=sizeof pixels)sysfatal("save curves: %r");
    close(fd);
    freeimage(ink);
    freeimage(dst);
}
void coverwindow(void);
void checktop(void);
void checkpointer(int,int);
void main(int argc, char **argv) {
  Mouse m;
  Rectangle r;
  int i, resized;
  ARGBEGIN{}ARGEND
  winsize = "180x150";
  if(argc>0 && !strcmp(argv[0],"display")){
    display=_initdisplay(nil,"display-only");
    if(!display || display->screenimage || display->defaultfont || display->firstfont ||
       display->windows || display->imageid!=2 || display->dpi<=0)
      sysfatal("display-only startup: %r");
    Image *base=display->image;
    if(!base || base->id || !eqrect(base->r,Rect(0,0,180,150)) ||
       display->white->id!=1 || display->black->id!=2 ||
       display->white->chan!=GREY1 || display->black->chan!=GREY1 ||
       !display->white->repl || !display->black->repl ||
       display->opaque!=display->white || display->transparent!=display->black)
      sysfatal("display-only images");
    display->screenimage=base;
    if(getwindow(display,Refbackup)<0 || display->image!=base || screen->id!=3)
      sysfatal("display-only attach: %r");
    closedisplay(display);
    exits(nil);
  }
  if(argc>0){
    int height=atoi(argv[0]);
    if(initdraw(nil,argc>1 ? argv[1] : nil,"initdraw-check")<0){
      if(height==0)exits(nil);
      sysfatal("initdraw: %r");
    }
    if(!height || font!=display->defaultfont || font->height!=height ||
       stringwidth(font,"AA")!=18 || screen->id!=3)
      sysfatal("initdraw font height=%d image=%d",font->height,screen->id);
    Font *before=font, *builtinface=display->firstfont;
    if(!builtinface || builtinface==font || builtinface->height!=15 ||
       builtinface->next!=font || font->prev!=builtinface || display->lastfont!=font ||
       builtinface->cacheimage || strcmp(builtinface->namespec,"*default*"))
      sysfatal("initdraw font list");
    loadhidpi(builtinface);
    if(builtinface->height!=30 || font->height!=height)sysfatal("independent startup fonts");
    if(getwindow(display,Refbackup)<0 || before!=display->defaultfont ||
       builtinface!=display->firstfont || builtinface->height!=15)
      sysfatal("initdraw reattach: %r");
    closedisplay(display);
    exits(nil);
  }
  if(initdraw(nil,nil,"resize-check") < 0)sysfatal("init %r");
  print("starting %dx%d\n",Dx(screen->r),Dy(screen->r));
  if(getwindow(display,Refbackup)<0)sysfatal("refresh %r");
  for(i=0;i<3;i++){
    r = Rect(5,7,205+i*35,167+i*27);
    if(_displayresize(display,r)<0)sysfatal("resize request %r");
    do {
      if(_displayrdmouse(display,&m,&resized)<0)sysfatal("read %r");
    }while(!resized);
    if(getwindow(display,Refbackup)<0)sysfatal("getwindow %r");
    print("resized %dx%d\n",Dx(screen->r),Dy(screen->r));
    draw(screen,screen->r,display->black,nil,ZP);
    if(flushimage(display,1)<0)sysfatal("flush %r");
  }
  displayformats();
  fontdpi();
  clientops();
  curves();
  refreshwindows();
  fillwindows();
  drawbase();
  sharedbase();
  clippedbase();
  packedcopy();
  layerinputs(0,0);
  layerinputs(1,0);
  layerinputs(0,1);
  layerinputs(1,1);
  moveclip(0);
  moveclip(1);
  unloadclip(0);
  unloadclip(1);
  loadclip(0);
  loadclip(1);
  packedloads(0);
  packedloads(1);
  packededges(0);
  packededges(1);
  hiddenwrites(0);
  hiddenwrites(1);
  freescreenbase();
  moveparent();
  attachscreen();
  sharedimages();
  stalescreens();
  drawreplies();
  coverwindow();
  if(_displaytop(display)<0)sysfatal("top: %r");
  checktop();
  if(_displaymoveto(display,Pt(57,89))<0)sysfatal("move pointer: %r");
  checkpointer(57,89);
  if(_displaymoveto(display,Pt(-9,245))<0)sysfatal("move outside: %r");
  checkpointer(-9,245);
  closedisplay(display);
  exits(nil);
}
C
cat >"$tmp/observe.c" <<'C'
#include <X11/Xlib.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
static Display *d;
static Window target,root;
static Window top(void) {
    Window parent,r,*children,w;
    unsigned int count;
    if(!XQueryTree(d,root,&r,&parent,&children,&count) || !count)abort();
    w=children[count-1];
    XFree(children);
    return w;
}
void coverwindow(void) {
    Window cover;
    d=XOpenDisplay(NULL);
    if(!d)abort();
    root=DefaultRootWindow(d);
    target=top();
    XMoveWindow(d,target,100,100);
    cover=XCreateSimpleWindow(d,root,100,100,300,250,0,0,0);
    XMapRaised(d,cover);
    XSetInputFocus(d,cover,RevertToPointerRoot,CurrentTime);
    XSync(d,False);
}
void checktop(void) {
    Window focus;
    int mode;
    for(int i=0;i<100;i++){
        XGetInputFocus(d,&focus,&mode);
        if(focus==target && top()==target)return;
        usleep(10000);
    }
    fprintf(stderr,"devdraw did not raise and focus the window\n");
    exit(1);
}
void checkpointer(int x,int y) {
    Window r,child;
    int rx,ry,wx,wy;
    unsigned int mask;
    for(int i=0;i<100;i++){
        if(XQueryPointer(d,target,&r,&child,&rx,&ry,&wx,&wy,&mask) && wx==x && wy==y)return;
        usleep(10000);
    }
    fprintf(stderr,"expected pointer %d,%d got %d,%d\n",x,y,wx,wy);
    exit(1);
}
C
cc -I"$PLAN9/include" -I/usr/X11R6/include "$tmp/client.c" "$tmp/observe.c" -L/usr/X11R6/lib -lX11 -L"$PLAN9/lib" -lmemlayer -lmemdraw -ldraw -lmux -lthread -l9 -lm -lpthread -o "$tmp/client"
export DISPLAY=:$((5000+$$%3000)) XAUTHORITY="$tmp/auth"
touch "$XAUTHORITY"
xauth add "$DISPLAY" . "$(openssl rand -hex 16)"
Xvfb "$DISPLAY" -screen 0 800x600x24 -nolisten tcp -auth "$XAUTHORITY" &
server=$!
sleep 1
kill -0 "$server"
unset font visibleclicks
# Different advances identify the selected subfont independently of its name.
export P9_TEST_FONT="$tmp/choices.font"
unset P9_TEST_VIRTUAL_FONT
if [ -x "$PLAN9/bin/fontsrv" ] && [ -f /usr/X11R6/lib/X11/fonts/TTF/DejaVuSans.ttf ]; then
    export P9_TEST_VIRTUAL_FONT="$tmp/mixed.font"
    printf '24 19\n65 65 1 /mnt/font/DejaVuSans/15a/x000040.bit\n66 66 66 *default*\n67 67 /mnt/font/AbsentFace-9/15a/x000040.bit\n68 68 /mnt/font/DejaVuSans/15a/x000041.bit\n' > "$P9_TEST_VIRTUAL_FONT"
fi
# C has a missing file, D an invalid offset, and E and G zero-width glyphs.
# Each also has a later usable range. Rune 0 maps to the default 'F'.
cat >"$P9_TEST_FONT" <<'FONT'
20 16
0 0 70 *default*
65 65 65 choices
66 66 66 *default*
67 67 67 absent
68 68 500 choices
69 69 0 blank
71 71 1 blank
67 72 67 choices
FONT
printf '%11s %11d %11d %11d %11d \000%11d %11d %11d ' k1 0 0 1 1 2 1 1 >"$tmp/blank"
printf '\000\000\000\000\000\000\000\000\000\000\000\000\001\000\000\000\000\000' >>"$tmp/blank"
printf '10 6\n0 255 high\n' >"$P9_TEST_FONT.top"
printf '14 14\n0 255 low\n' >"$P9_TEST_FONT.bottom"
cp src/font/lucm/latin1.9 "$tmp/high"
cp src/font/lucm/latin1.9 "$tmp/low"
# A narrower glyph in a deeper subfont forces a cache change without
# increasing cell width. A patterned foreground exposes batch boundaries.
printf '4 3\n65 65 mask1\n66 66 mask2\n67 67 mask4\n68 68 mask8\n69 69 mask8b\n70 70 mask8b\n71 71 mask8\n72 72 mask8b\n73 73 mask8\n74 74 mask8.3\n75 75 mask8.3\n' >"$P9_TEST_FONT.depth"
# Scaling a Fontchar narrows both the unsigned advance and signed bearing.
{
    printf '%11s %11d %11d %11d %11d ' k1 0 0 3 3
    printf '\340\340\340'
    printf '%11d %11d %11d ' 3 4 3
    printf '\000\000\000\003\177\202\001\000\000\003\000\200'
    printf '\002\000\000\003\201\377\003\000\000\000\000\000'
} >"$tmp/wrap"
for depth in 1 2 4 8; do
    {
        printf '%11s %11d %11d %11d %11d ' "k$depth" 0 0 3 3
        case $depth in
            1) printf '\340\240\340' ;;
            2) printf '\320\160\340' ;;
            4) printf '\370\100\202\360\117\200' ;;
            8) printf '\377\234\200\210\126\060\100\203\377' ;;
        esac
        printf '%11d %11d %11d ' 1 4 3
        printf '\000\000\000\003\000\003'
        if [ "$depth" = 2 ]; then printf '\002'; else printf '\003'; fi
        printf '\000\000\000\000\000'
    } >"$tmp/mask$depth"
done
printf '04\n0x3\t0101 0x41 mask1 66\n0x42 broken 0103 67 mask8\n68 68 broken\n' >"$P9_TEST_FONT.bad"
awk 'BEGIN {print "4 3"; for(i=65;i<120;i++) print i, i, "mask1"}' >"$P9_TEST_FONT.many"
printf 'bad' >"$tmp/broken.3"
cp "$tmp/mask1" "$tmp/broken.0"
cp "$tmp/mask8" "$tmp/mask8b"
mv "$tmp/mask8" "$tmp/mask8.3"
cp src/font/fixed/4x6.0000 "$tmp/choices"
cp src/font/fixed/5x7.0000 "$tmp/choices.0"
cp src/font/fixed/6x10.0000 "$tmp/choices.1"
cp src/font/fixed/7x13.0000 "$tmp/choices.2"
cp src/font/fixed/8x13.0000 "$tmp/choices.3"
# Both clients report each failed subfont read. The OS-specific error
# text after the file name depends on the input reader.
check_subfont_reads() {
    if ! "$@" 2>"$tmp/subfont.err" ||
       [ "$(grep -Fc "getsubfont: can't read $tmp/broken.3:" "$tmp/subfont.err")" != 7 ]; then
        cat "$tmp/subfont.err" >&2
        return 1
    fi
    if [ -n "${P9_TEST_VIRTUAL_FONT:-}" ]; then
        if [ "$(grep -Fc "getsubfont: can't open /mnt/font/AbsentFace-9/15a/x000040.bit:" "$tmp/subfont.err")" != 2 ] ||
           [ "$(grep -Fc "getsubfont: can't open /mnt/font/DejaVuSans/15a/x000041.bit:" "$tmp/subfont.err")" != 1 ]; then
            cat "$tmp/subfont.err" >&2
            return 1
        fi
    fi
    sed "s/getsubfont: can't read .*//; s/getsubfont: can't open .*//; /^$/d" "$tmp/subfont.err" >&2
}
check_subfont_reads env PATH="$PLAN9/bin:$PATH" P9_TEST_CURVES="$tmp/ref.pixels" PLAN9_DISPLAY=x11 DEVDRAW="$PLAN9/bin/devdraw" timeout 10s "$tmp/client" >"$tmp/ref"
check_subfont_reads env PATH="$PLAN9/bin:$PATH" P9_TEST_CURVES="$tmp/port.pixels" PLAN9_DISPLAY=x11 DEVDRAW="$bin/devdraw" timeout 10s "$tmp/client" >"$tmp/port"
diff -u "$tmp/ref" "$tmp/port"
cmp "$tmp/ref.pixels" "$tmp/port.pixels"
cmp "$tmp/ref.pixels.scaled" "$tmp/port.pixels.scaled"
cmp "$tmp/ref.pixels.packed" "$tmp/port.pixels.packed"
# Compare startup and layer operations from both clients against
# both the original and ported servers on this same private display.
zig test src/drawclient_test.zig -lc --test-filter 'libdraw named attachment' --test-filter 'libdraw initdraw' --test-no-exec -femit-bin="$tmp/layers"
for drawserver in "$PLAN9/bin/devdraw" "$bin/devdraw"; do
    export PLAN9_DISPLAY=x11 DEVDRAW="$drawserver"
    font=src/font/no-such-font timeout 5s "$tmp/client" display
    timeout 5s "$tmp/client" 15
    font=src/font/lucm/unicode.9.font timeout 5s "$tmp/client" 17
    font=src/font/no-such-font timeout 5s "$tmp/client" 15 '*default*'
    font=src/font/no-such-font timeout 5s "$tmp/client" 0 2>"$tmp/font.err"
    grep -q "can't open font" "$tmp/font.err"
    font=src/font/lucm/unicode.9.font timeout 5s "$tmp/client" 0 '' 2>"$tmp/font.err"
    grep -q "can't open font" "$tmp/font.err"
    check_subfont_reads env P9_TEST_CURVES="$tmp/ref.pixels" PLAN9_DISPLAY=x11 P9_TEST_DEVDRAW="$drawserver" timeout 15s "$tmp/layers"
done
