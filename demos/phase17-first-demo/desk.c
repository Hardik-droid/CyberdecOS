// Phase 17 standalone GTK3 home. Only uses the public GTK, GDK and Cairo C ABI.
#include <math.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>
#include <glob.h>
#include <stdint.h>
typedef void *P;
typedef void (*Fn)(void);
extern void gtk_init(int*,char***),gtk_widget_show_all(P),gtk_main(void),gtk_window_set_title(P,const char*),gtk_window_maximize(P),gtk_window_set_decorated(P,int),gtk_widget_add_events(P,int),gtk_widget_queue_draw(P),gtk_container_add(P,P),gtk_window_set_default_size(P,int,int);
extern P gtk_window_new(int),gtk_drawing_area_new(void);
extern int gtk_widget_get_allocated_width(P),gtk_widget_get_allocated_height(P),gdk_event_get_coords(P,double*,double*);
extern unsigned long g_signal_connect_data(P,const char*,Fn,P,P,int);
extern unsigned gtk_widget_add_tick_callback(P,int(*)(P,P,P),P,P);
extern unsigned g_timeout_add(unsigned,int(*)(P),P);
extern int g_spawn_command_line_async(const char*,P);
extern int64_t g_get_monotonic_time(void);
extern P cairo_image_surface_create_from_png(const char*),cairo_image_surface_create(int,int,int),cairo_create(P),cairo_pattern_create_linear(double,double,double,double);
extern int cairo_image_surface_get_width(P),cairo_image_surface_get_height(P),cairo_surface_status(P),cairo_surface_write_to_png(P,const char*);
extern void cairo_save(P),cairo_restore(P),cairo_destroy(P),cairo_surface_destroy(P),cairo_paint(P),cairo_fill(P),cairo_stroke(P),cairo_clip(P),cairo_close_path(P),cairo_new_sub_path(P),cairo_set_source(P,P),cairo_set_source_surface(P,P,double,double),cairo_set_source_rgba(P,double,double,double,double),cairo_paint_with_alpha(P,double),cairo_set_line_width(P,double),cairo_set_line_cap(P,int),cairo_set_line_join(P,int),cairo_translate(P,double,double),cairo_scale(P,double,double),cairo_rotate(P,double),cairo_arc(P,double,double,double,double,double),cairo_move_to(P,double,double),cairo_line_to(P,double,double),cairo_rectangle(P,double,double,double,double),cairo_select_font_face(P,const char*,int,int),cairo_set_font_size(P,double),cairo_text_extents(P,const char*,double*),cairo_show_text(P,const char*),cairo_pattern_add_color_stop_rgba(P,double,double,double,double,double),cairo_pattern_destroy(P);
#define PI 3.14159265
#define white 0xffffff
#define RGB(i) (((i)>>16)&255)/255.,(((i)>>8)&255)/255.,((i)&255)/255.
#define save() cairo_save(c)
#define pop() cairo_restore(c)
#define at(x,y) cairo_translate(c,x,y)
#define move(x,y) cairo_move_to(c,x,y)
#define line(x,y) cairo_line_to(c,x,y)
#define fill() cairo_fill(c)
#define stroke(w) do{cairo_set_line_width(c,w);cairo_stroke(c);}while(0)
#define connect(o,s,f) g_signal_connect_data(o,s,(Fn)f,0,0,0)
static P c,win,area,wall,blur,cache;
static int W,H,page,target,instant,dark,mem,battery=-1,charging,monthshift,pressed=-1,preview;
static double progress,ox,oy;
static struct tm now;
static char actionfile[4096],msg[128];
static int64_t last,toast;
static void color(unsigned v,double a){cairo_set_source_rgba(c,RGB(v),a);}
static void grad(double x,double y,double w,double h,unsigned a,unsigned b,double u,double v){
 P g=cairo_pattern_create_linear(x,y,x+w,y+h);cairo_pattern_add_color_stop_rgba(g,0,RGB(a),u);cairo_pattern_add_color_stop_rgba(g,1,RGB(b),v);cairo_set_source(c,g);cairo_pattern_destroy(g);
}
static void box(double x,double y,double w,double h,double r){
 r=fmin(r,fmin(w,h)/2);cairo_new_sub_path(c);cairo_arc(c,x+w-r,y+r,r,-PI/2,0);cairo_arc(c,x+w-r,y+h-r,r,0,PI/2);cairo_arc(c,x+r,y+h-r,r,PI/2,PI);cairo_arc(c,x+r,y+r,r,PI,1.5*PI);cairo_close_path(c);
}
static void rect(double x,double y,double w,double h,double r,unsigned co,double a){color(co,a);box(x,y,w,h,r);fill();}
static void dot(double x,double y,double r){cairo_arc(c,x,y,r,0,2*PI);fill();}
static void txt(const char*s,double x,double y,double size,int bold,int center,unsigned co,double alpha){
 double b[6];cairo_select_font_face(c,"Liberation Sans",0,bold);cairo_set_font_size(c,size);cairo_text_extents(c,s,b);
 move(x-(center?b[0]+b[2]/2:0),y-b[1]-b[3]/2);color(co,alpha);cairo_show_text(c,s);
}
#define label(s,x,y,n) txt(s,x,y,n,1,1,white,1)
static void backdrop(P im){
 save();double iw=cairo_image_surface_get_width(im),ih=cairo_image_surface_get_height(im);
 double scale=fmax(W/iw,H/ih);at((W-iw*scale)/2,(H-ih*scale)*(W>H?.32:.5));cairo_scale(c,scale,scale);cairo_set_source_surface(c,im,0,0);cairo_paint(c);pop();
}
static void glass(double x,double y,double w,double h,double r,double density){
 for(int i=1;i<=6;i++)rect(x-i,y+6-i,w+2*i,h+2*i,r+i,0x020328,.022);
 save();box(x,y,w,h,r);cairo_clip(c);backdrop(blur);color(0x080e32,density+(dark?.18:0));cairo_paint(c);
 grad(x,y,w*.4,h,white,0xa2d8ff,.21,.035);cairo_paint(c);pop();
 grad(x,y,w*.25,h,white,0xc0d8ff,.68,.23);box(x+.75,y+.75,w-1.5,h-1.5,r);stroke(1.5);
}
enum {APPS,FILES,WEB,TERM,CALC,SET,CAL,MON,NOTE,PDF,NET,KEY,CTRL,REDUCE,DIM,PREV,NEXT,VOLD,VOLU,MUTE,CLOSE,PLAY};
static int play_available,calendar_layer;
static char playfile[1024];
static const char *names[]={"Apps","Files","Browser","Terminal","Calculator","Settings","Calendar","Activity","Notes","PDF Reader","Network","Keyboard","Controls"};
static const char *commands[]={0,"cyberdeck-shell --view files","netsurf-gtk","/usr/local/bin/cyber-osk terminal","galculator","cyberdeck-shell --view settings",0,"foot htop","/usr/local/bin/cyber-osk notes","zathura","cyberdeck-shell --view network","/usr/local/bin/cyber-osk toggle",0};
typedef struct {double x,y,w,h;int id;} Hit;
static Hit hits[40];static int count;
static void hit(double x,double y,double w,double h,int id){if(count<40)hits[count++]=(Hit){x,y,w,h,id};}
static int locate(double x,double y){for(int i=count-1;i>=0;i--){Hit a=hits[i];if(x>=a.x&&x<a.x+a.w&&y>=a.y&&y<a.y+a.h)return a.id;}return -1;}
static void icon(int id,double x,double y,double sz){
 static const unsigned a[]={0x998aff,0x65ddff,0x24bfba,0x404863,0x454969,0xc9d8ed,white,0x283450,0xffd134,0xff7185,0x38d8fb,0x8d9fff,0x29d6bd};
 static const unsigned b[]={0x5030ea,0x0865ed,0x194478,0x080e1e,0x121730,0x526485,0xe8eef8,0x070d22,0xff9800,0xef2541,0x0c6cfc,0x4448cf,0x007783};
 save();at(x,y);double s=sz/64.*(pressed==id?.89:1);cairo_scale(c,s,s);at(-32,-32);
 rect(0,3,64,64,16,0x01062a,.22);grad(8,0,15,64,a[id],b[id],1,1);box(0,0,64,64,16);fill();color(white,.45);box(.55,.55,62.9,62.9,15.5);stroke(1.1);
 color(white,1);
 switch(id){
 case APPS:for(int i=0;i<4;i++)rect(13+21*(i%2),13+21*(i/2),17,17,5,white,.98);break;
 case FILES:rect(9,15,21,15,4,0xc8f3ff,1);rect(9,19,46,29,5,0xc8f3ff,1);grad(0,23,0,26,white,0x80deff,1,1);box(8,24,48,26,5);fill();break;
 case WEB:
    at(32,32);
    color(0xd7fff4,.96);cairo_arc(c,0,0,21,0,2*PI);stroke(2.6);
    save();cairo_scale(c,.48,1);cairo_arc(c,0,0,21,0,2*PI);stroke(2.8);pop();
    move(-20,0);line(20,0);stroke(2.1);
    save();at(0,-8);cairo_scale(c,1,.23);cairo_arc(c,0,0,19,0,PI);stroke(2.4);pop();
    save();at(0,8);cairo_scale(c,1,.23);cairo_arc(c,0,0,19,PI,2*PI);stroke(2.4);pop();
    color(0x75ffe1,1);dot(16,-15,3.4);break;
 case TERM:move(14,19);line(27,31);line(14,43);move(32,44);line(49,44);stroke(4.6);break;
 case CALC:rect(12,10,40,11,4,white,.95);for(int i=0;i<6;i++){color(i%3==2?0xffae2e:0xe5ecfa,1);dot(17+(i%3)*15,32+(i/3)*15,5.5);}break;
 case SET:at(32,32);color(0x263452,1);dot(0,0,23);for(int i=0;i<14;i++){color(0xd3dfee,1);move(0,14);line(0,20);stroke(3.4);cairo_rotate(c,PI/7);}cairo_arc(c,0,0,13,0,2*PI);stroke(4);dot(0,0,6);break;
 case CAL:{char day[9];strftime(day,9,"%a",&now);txt(day,32,14,14,1,1,0xf53d58,1);snprintf(day,9,"%d",now.tm_mday);txt(day,32,39,32,0,1,0x111830,1);break;}
 case MON:color(0x57fbc8,1);move(8,35);line(19,35);line(26,14);line(36,49);line(44,30);line(55,30);stroke(4);break;
 case NOTE:rect(10,12,44,42,5,white,1);for(int i=0;i<3;i++)rect(16,22+9*i,30-5*i,2,1,0xb5a489,1);break;
 case PDF:label("PDF",32,32,21);break;
 case NET:for(int i=0;i<3;i++){cairo_arc(c,32,48,12+9*i,-2.36,-.78);stroke(4);}dot(32,48,3);break;
 case KEY:for(int i=0;i<15;i++)rect(10+(i%5)*9,16+i/5*9,7,7,1.6,white,.95);rect(18,44,28,5,2,white,1);break;
 case CTRL:for(int i=0;i<2;i++){rect(10,19+i*18,44,8,4,white,.95);color(0x0ca18d,1);dot(24+16*i,23+i*18,9);color(white,1);dot(24+16*i,23+i*18,6);}break;
 }
 pop();
}
#include "gestures.h"
static void home(void){
 backdrop(wall);grad(0,0,0,H,0x020628,0x09062f,W>H?.5:.17,.06);cairo_paint(c);
 if(dark){color(0x050a23,.42);cairo_paint(c);}
 char t[80],d[80];strftime(t,80,"%H:%M",&now);strftime(d,80,"%A, %e %B",&now);
 int tall=H>W,compact=H<565;
 double ty=tall?H*.177:H*.309;
 double fs=fmin(W*.205,tall?H*.147:H*.165);
 txt(d,W/2.,ty-fs*.62-14,fmin(26,fs*.196),1,1,white,.94);
 txt(t,W/2.,ty+5,fs,1,1,white,.98);
 hit(W/2.-fs*1.26,ty-fs*.88,fs*2.52,fs*1.45,CAL);
 double step=fmin(92,(W-54.)/6),dy=H-fmin(85,step*.91)-13,size=step*.72;
 double dw=step*6+20,dh=size+36;
 if(!compact && W>540){
 double w=fmin(278,(W-84)/2.),y=tall?H-362:dy-223;
 if(y<ty+fs*.56)y=ty+fs*.56;
 double x=W/2.-w-10,h=146;
 if(y+h<dy-dh/2-13){
 glass(x,y,w,h,28,.27);hit(x,y,w,h,CAL);
 strftime(d,80,"%B",&now);txt(d,x+22,y+31,21,1,0,white,1);
 strftime(d,80,"%Y",&now);label(d,x+w-43,y+31,15);
 double sp=(w-36)/7;
 for(int j=0;j<7;j++){
  int index=(now.tm_wday+6)%7;
  struct tm z=now;z.tm_mday+=j-index;mktime(&z);double cx=x+18+sp*(j+.5);
  strftime(d,80,"%a",&z);d[1]=0;txt(d,cx,y+71,14,1,1,white,.78);
  if(j==index){color(white,.98);dot(cx,y+105,sp*.46);}
  snprintf(d,80,"%d",z.tm_mday);txt(d,cx,y+105,16,1,1,j==index?0x22357b:white,1);
 }
 x+=w+20;glass(x,y,w,h,28,.32);hit(x,y,w,h,CTRL);
 txt("System",x+22,y+31,21,1,0,white,1);
 color(white,.82);move(x+w-32,y+25);line(x+w-26,y+31);line(x+w-32,y+37);stroke(2.3);
 int pct=battery>=0?battery:mem;
 color(white,.2);cairo_arc(c,x+54,y+93,29,0,2*PI);stroke(6);
 color(0x70ffe0,1);cairo_arc(c,x+54,y+93,29,-PI/2,2*PI*pct/100-PI/2);stroke(6);
 snprintf(d,80,"%d%%",pct);label(d,x+54,y+93,16);
 txt(battery>=0?(charging?"Charging":"Battery"):"Memory",x+103,y+81,19,1,0,white,1);
 if(battery>=0)snprintf(d,80,"RAM   %d%%",mem);else strcpy(d,"RAM in use");
 txt(d,x+103,y+108,15,0,0,white,.85);
 }}
 double x=W/2.-dw/2;
 glass(x,dy-dh/2,dw,dh,dh*.33,.16);
 for(int i=0;i<6;i++){
  double cx=x+10+step*(i+.5);
  icon(i,cx,dy,size);hit(cx-step/2,dy-dh/2,step,dh,i);
 }
 if(H>440){
  rect(W/2.-54,H-15,108,5,2.5,white,.94);
  hit(W/2.-90,H-44,180,44,APPS);
 }
}
static void tile(double x,double y,double w,double h,const char*name,int id,int pict,int on){
 rect(x,y,w,h,19,white,pressed==id?.6:on?.95:.145);
 if(w>186){icon(pict,x+33,y+h/2,39);txt(name,x+62,y+h/2,16,1,0,on?0x22316a:white,1);}
 else txt(name,x+w/2,y+h/2,15,1,1,on?0x22316a:white,1);
 hit(x,y,w,h,id);
}
static double py,px,pw,ph;
static void chip(double x,double y,double w,double h,const char*s,int id,int on){
 rect(x,y,w,h,17,white,pressed==id?.56:on?.92:.135);
 txt(s,x+w/2,y+h/2,17,1,1,on?0x182458:white,1);hit(x,y,w,h,id);
}
static void panel_contents(double x,double y,double w,double h){
 int app=page==1,ctrl=page==2;
 if(calendar_layer!=1)glass(x,y,w,h,36,.58);
 char s[70];
 if(page==3){struct tm z=now;z.tm_mday=1;z.tm_mon+=monthshift;mktime(&z);strftime(s,70,"%B %Y",&z);}
 else strcpy(s,app?"Applications":"Control Center");
 if(calendar_layer!=2)txt(s,x+30,y+42,26,1,0,white,1);
 if(calendar_layer!=1)chip(x+w-67,y+17,48,48,"×",CLOSE,0);
 if(app){
  if(play_available&&w>=425)chip(x+w-217,y+17,140,48,"Play Store",PLAY,0);
  double dx=(w-36)/4,dy=(h-94)/3,sz=fmin(70,dy*.57);
  for(int i=0;i<12;i++){
   double cx=x+18+dx*(i%4+.5),cy=y+78+dy*(i/4+.5);
   int id=i+1;icon(id,cx,cy-12,sz);
   label(names[id],cx,cy+sz*.5+8,fmin(16,dx*.167));hit(cx-dx/2,cy-dy/2,dx,dy,id);
  }
 }else if(ctrl){
  double b=(w-64)/2,r=(h-110)/4;
  tile(x+26,y+84,b,r-10,"Network",NET,NET,0);tile(x+38+b,y+84,b,r-10,"Keyboard",KEY,KEY,0);
  chip(x+26,y+84+r,b,r-10,"Dim wallpaper",DIM,dark);chip(x+38+b,y+84+r,b,r-10,"Reduce motion",REDUCE,instant);
  double dw=(w-76)/3;
  chip(x+26,y+84+2*r,dw,r-10,"Vol −",VOLD,0);chip(x+38+dw,y+84+2*r,dw,r-10,"Mute",MUTE,0);chip(x+50+2*dw,y+84+2*r,dw,r-10,"Vol +",VOLU,0);
  tile(x+26,y+84+3*r,b,r-10,"Activity",MON,MON,0);tile(x+38+b,y+84+3*r,b,r-10,"Settings",SET,SET,0);
 }else{
  if(calendar_layer!=1){
   chip(x+w-180,y+17,48,48,"‹",PREV,0);chip(x+w-124,y+17,48,48,"›",NEXT,0);
  }
  if(calendar_layer==2)return;
  struct tm z=now;z.tm_mday=1;z.tm_mon+=monthshift;mktime(&z);int month=z.tm_mon,first=(z.tm_wday+6)%7;
  double dx=(w-42)/7,dy=(h-85)/7;
  for(int i=0;i<7;i++){s[0]="MTWTFSS"[i];s[1]=0;txt(s,x+21+dx*(i+.5),y+79+.5*dy,16,1,1,white,.62);}
  for(int j=first;z.tm_mon==month;j++){
   double cx=x+21+dx*(j%7+.5),cy=y+79+dy*(j/7+1.5);
   int today=!monthshift&&z.tm_mday==now.tm_mday;
   if(today){color(white,1);dot(cx,cy,dy*.41);}
   snprintf(s,70,"%d",z.tm_mday);txt(s,cx,cy,18,today,1,today?0x152456:white,1);
   z.tm_mday++;mktime(&z);
  }
 }
}
static void setup(void){cairo_set_line_cap(c,1);cairo_set_line_join(c,1);}
static double release_slope,release_speed;
#include "motion.h"
static void notice(const char*s){snprintf(msg,sizeof msg,"%s",s);toast=g_get_monotonic_time()+1800000;queue();}
static void run(const char*s){if(!g_spawn_command_line_async(s,0))notice("Could not open app");}
static void activate(int id){
 switch(id){
 case PLAY:if(play_available)run("/usr/local/bin/aurora-play --launch");break;
 case APPS:go(1);break;case CTRL:go(2);break;case CAL:go(3);break;
 case CLOSE:go(0);break;case PREV:case NEXT:turn=id==NEXT?1:-1;horizontal=1;touch.drag=0;settle(0);break;
 case DIM:dark=!dark;dirty();clear_sheets();break;case REDUCE:instant=!instant;break;
 case VOLD:run("/usr/local/bin/aurora-volume down");break;
 case VOLU:run("/usr/local/bin/aurora-volume up");break;
 case MUTE:run("/usr/local/bin/aurora-volume mute");break;
 default:if(id>0&&id<CTRL&&commands[id]){go(0);run(commands[id]);}
 }
 queue();
}
#include "input.h"
static void stats(void){
 FILE*f=fopen("/proc/meminfo","r");char s[200];long total=0,avail=0;
 if(f){while(fgets(s,sizeof s,f)){if(sscanf(s,"MemTotal: %ld",&total)==1)continue;if(sscanf(s,"MemAvailable: %ld",&avail)==1)break;}fclose(f);}
 if(total>0&&avail>0)mem=100-100*avail/total;
 snprintf(s,sizeof s,"%s/aurora-cell",getenv("XDG_RUNTIME_DIR"));
 f=fopen(s,"r");if(f){
  int a;char state[32]={0};
  if(fscanf(f,"%d %31s",&a,state)>=1&&a>=0&&a<=100){battery=a;charging=!strcmp(state,"Charging");}
  fclose(f);
 }
}
static int tick(P data){
 (void)data;static int step;time_t t=time(0);struct tm z=*localtime(&t);
 if(!animating&&!touch.live&&(z.tm_min!=now.tm_min||step++%80==0)){
  int m=mem,b=battery,ch=charging;
  if(z.tm_yday!=now.tm_yday)clear_sheets();
  stats();
  if(m!=mem||b!=battery||ch!=charging||z.tm_min!=now.tm_min){dirty();queue();}
  now=z;
 }
 if(!animating&&!touch.live&&!page&&cache&&W>300&&H>180){
  // Warm at most one panel per idle interval, never on the first swipe.
  for(int i=1;i<=3;i++)if(!sheets[i].bitmap){
   bake(i,0);count=saved_n;memcpy(hits,saved,count*sizeof(Hit));break;
  }
 }
 if(!animating&&!touch.live&&playfile[0]){
  static int was_apps;
  if(page==1&&!was_apps)run("/usr/local/bin/aurora-play --probe");
  was_apps=page==1;
  int ready=access(playfile,F_OK)==0;
  if(ready!=play_available){play_available=ready;drop_sheet(1);if(page==1)queue();}
 }
 if(toast&&g_get_monotonic_time()>=toast){toast=0;queue();}
 FILE*f=fopen(actionfile,"r");if(f){char s[32]={0};if(fgets(s,sizeof s,f)){
  if(!strncmp(s,"apps",4))go(1);else if(!strncmp(s,"controls",8))go(2);else {go(0);run("/usr/local/bin/cyber-osk hide");}
 }fclose(f);unlink(actionfile);}
 return 1;
}
static int stay(P w,P e,P d){(void)w;(void)e;(void)d;go(0);return 1;}
int main(int argc,char **argv){
 preview=argc==5&&!strcmp(argv[1],"--preview");
 if(!preview && chdir("/usr/local/share/aurora"))return 2;
 wall=cairo_image_surface_create_from_png("wall.png");blur=cairo_image_surface_create_from_png("frost.png");
 if(cairo_surface_status(wall)||cairo_surface_status(blur))return 3;
 time_t t=time(0);now=*localtime(&t);
 if(preview){
  now.tm_hour=9;now.tm_min=41;now.tm_year=126;now.tm_mon=11;now.tm_mday=30;mktime(&now);battery=78;mem=42;
  int w=atoi(argv[2]),h=atoi(argv[3]);page=atoi(argv[4]);progress=1;
  P im=cairo_image_surface_create(1,w,h),ctx=cairo_create(im);render(ctx,w,h);
  char name[64];snprintf(name,sizeof name,"home-%d-%d.png",w,page);return cairo_surface_write_to_png(im,name);
 }
 if(getenv("HOME") && chdir(getenv("HOME")))return 4;
 gtk_init(&argc,&argv);snprintf(actionfile,sizeof actionfile,"%s/cyberdeck-panel-action",getenv("XDG_RUNTIME_DIR"));
 if(!access("/usr/bin/waydroid",X_OK))snprintf(playfile,sizeof playfile,"%s/aurora-play.available",getenv("XDG_RUNTIME_DIR"));
 win=gtk_window_new(0);gtk_window_set_title(win,"CyberspaceOS Desktop");gtk_window_set_decorated(win,0);gtk_window_set_default_size(win,600,480);
 area=gtk_drawing_area_new();bind_input(area);gtk_container_add(win,area);
 connect(area,"draw",draw);init_strip();connect(win,"delete-event",stay);
 notice("Left for Apps  ·  Right for Controls");gtk_window_maximize(win);gtk_widget_show_all(win);g_timeout_add(150,tick,0);gtk_main();return 0;
}
