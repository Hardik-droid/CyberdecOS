// Exercise the production signal handlers using GDK events. Replace process launch only.
#define main shell_main
#define g_spawn_command_line_async capture_launch
#include "desk.c"
#undef main
#include <assert.h>
static int launches,checks;
static char cmd[256];
int capture_launch(const char *s,P err){(void)err;launches++;snprintf(cmd,sizeof cmd,"%s",s);return 1;}
extern P gdk_event_new(int);
extern void gdk_event_free(P);
typedef struct {int kind;P window;signed char send;unsigned time;double x,y; P axes;unsigned state;P sequence;} TestTouch;
typedef struct {int kind;P window;signed char send;unsigned time;double x,y; P axes;unsigned state,button;} TestButton;
static P ctx,widget;
static int token1,token2;
static void ev(int kind, double x,double y,unsigned ms,int finger){
 P e=gdk_event_new(kind);
 if(kind>=EV_BEGIN){
  TestTouch *t=e;t->time=ms;t->x=x;t->y=y;t->sequence=finger==1?&token1:&token2;
  assert(gdk_event_get_event_sequence(e)==t->sequence);
 }else{
  TestButton *b=e;b->time=ms;b->x=x;b->y=y;if(kind!=EV_MOVE)b->button=1;
 }
 assert(gdk_event_get_time(e)==ms);
 input(widget,e,0);gdk_event_free(e);
}
static void done(int want){
 last=g_get_monotonic_time()-300000;frame(0,0,0);render(ctx,W,H);
 if(page!=want)fprintf(stderr,"unexpected page %d vs %d\n",page,want);
 assert(page==want&&progress==!!want&&!touch.live&&pressed==-1);checks++;
}
static void tap(double x,double y){ev(37,x,y,10,1);ev(39,x+2,y,104,1);}
static Hit get(int id){for(int i=0;i<count;i++)if(hits[i].id==id)return hits[i];abort();}
static void key(int id){Hit q=get(id);tap(q.x+q.w/2,q.y+q.h/2);}
static void suite(int w,int h){
 P im=cairo_image_surface_create(1,w,h);ctx=cairo_create(im);widget=(P)&token1;
 render(ctx,w,h);
 int x=w/2,y=h/2;
 ev(37,x,h-6,10,1);ev(38,x-3,h-60,70,1);
 assert(page==1&&progress>0&&progress<1);render(ctx,w,h);
 ev(39,x,h-80,121,1);done(1);
 key(CLOSE);done(0);
 ev(37,x,32,123,1);ev(38,x,80,147,1);ev(39,x,136,223,1);done(2);
 ev(37,x,y,200,1);ev(38,x,y-49,660,1);ev(39,x,y-62,891,1);done(0);
 ev(37,x,y,1,1);ev(39,x,y-26,118,1);done(1);
 tap(3,4);done(0);
 ev(37,x,y,1,1);ev(39,x,y-26,650,1);done(0);
 ev(37,x,y,1,1);ev(38,x,y-60,61,1);ev(40,0,0,84,1);done(0);
 ev(37,x,y,1,1);ev(38,x,y-120,50,1);ev(39,x,y-1,100,1);done(0);
 // Reverse the moving sheet halfway through settling, then cancel a re-grab.
 ev(37,x,y,1,1);ev(39,x-80,y,111,1);
 last=g_get_monotonic_time()-32000;frame(0,0,0);render(ctx,w,h);
 double mid=progress;assert(mid>0&&mid<1);
 ev(37,x,y,143,1);assert(touch.resume&&progress==mid);
 ev(38,x+33,y,170,1);assert(progress<mid&&progress>0);
 ev(39,x+100,y,199,1);done(0);
 ev(37,x,y,1,1);ev(39,x+80,y,111,1);
 ev(37,x,y,117,1);ev(40,0,0,121,1);done(2);key(CLOSE);done(0);
 ev(37,x,y,1,1);ev(39,x+85,y-80,202,1);done(0);
 ev(37,x,y,1,1);ev(39,x+180,y-50,202,1);done(2);
 ev(37,x,y,1,1);ev(39,x-90,y,222,1);done(0);
 ev(37,x,y,10,1);ev(38,x-75,y+2,82,1);render(ctx,w,h);
 assert(horizontal&&page==1&&progress>0&&progress<1&&px>(w-pw)/2);
 ev(39,x-130,y,142,1);done(1);
 ev(37,x,y,7,1);ev(38,x+65,y,62,1);ev(40,0,0,89,1);done(1);
 ev(37,x,y,7,1);ev(39,x+140,y,191,1);done(0);
 ev(37,x,y,7,1);ev(38,x-78,y,86,1);ev(39,x-4,y,191,1);done(0);
 ev(37,x,y,7,1);ev(39,x+37,y,511,1);done(0);
 ev(37,x,y,7,1);ev(39,x+37,y,101,1);done(2);
 ev(37,x,y,7,1);ev(39,x-97,y,110,1);done(0);
 key(CAL);done(3);
 ev(37,x,y,1,1);ev(38,x-60,y,90,1);render(ctx,w,h);assert(turn==1);
 ev(39,x-110,y,141,1);done(3);assert(monthshift==1);
 ev(37,x,y,1,1);ev(38,x+60,y,90,1);ev(40,0,0,99,1);done(3);assert(monthshift==1);
 ev(37,x,y,1,1);ev(39,x+91,y,121,1);done(3);assert(!monthshift);key(CLOSE);done(0);
 tap(x,h-7);done(1);key(CAL);done(3);key(NEXT);done(3);assert(monthshift==1);
 key(PREV);done(3);assert(!monthshift);key(CLOSE);done(0);
 Hit f=get(FILES);double cx=f.x+f.w/2,cy=f.y+f.h/2;launches=0;
 ev(37,cx,cy,100,1);ev(37,cx,cy,102,2);ev(39,cx,cy,121,2);ev(39,cx,cy,130,1);done(0);assert(!launches);
 ev(37,cx,cy,100,1);ev(38,cx,cy-60,150,1);ev(39,cx,cy-110,170,1);done(1);assert(!launches);
 key(TERM);done(0);assert(launches==1&&strstr(cmd,"cyber-osk terminal"));
 ev(4,cx,cy,171,0);ev(7,cx,cy,182,0);done(0);assert(launches==1);
 ignore_mouse_until=0;ev(4,cx,cy,38,0);ev(7,cx,cy,100,0);done(0);assert(launches==2&&strstr(cmd,"--view files"));
 ev(4,x,y,300,0);ev(3,x,y-60,352,0);ev(7,x,y-87,409,0);done(1);
 ev(4,x,y,300,0);ev(3,x,y+60,352,0);ev(7,x,y+87,409,0);done(0);
 ev(37,x,y,1,1);ev(38,x,y-75,28,1);lost_grab(0,0,0);done(0);
 ev(37,x,y,1,1);ev(38,x,y-100,68,1);render(ctx,w,h-80);done(0);render(ctx,w,h);
 key(APPS);done(1);key(CTRL);done(2);key(REDUCE);done(2);assert(instant);
 key(CLOSE);done(0);instant=0;
 strip=widget;ev(37,88,22,120,1);ev(38,91,-32,151,1);ev(39,96,-70,180,1);done(0);
 assert(launches==3&&strstr(cmd,"home-action home"));strip=NULL;
 cairo_destroy(ctx);cairo_surface_destroy(im);
}
int main(void){
 wall=cairo_image_surface_create_from_png("wall.png");blur=cairo_image_surface_create_from_png("frost.png");time_t t=time(NULL);now=*localtime(&t);
 suite(800,1232);suite(1280,752);suite(800,912);suite(1280,507);
 printf("%d GDK sequence checks passed\n",checks);
}
