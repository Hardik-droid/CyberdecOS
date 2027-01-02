#define main shell_main
#include "desk.c"
#undef main
extern unsigned char *cairo_image_surface_get_data(P);
extern void cairo_surface_flush(P);
static P im,ctx;
static int seq;
static void show(int n){
 render(ctx,800,1232);cairo_surface_flush(im);
 while(n-->0)fwrite(cairo_image_surface_get_data(im),4,800*1232,stdout);
}
static void glide(void){
 int64_t start=last;
 for(int k=1;k<=20;k++){
  last=g_get_monotonic_time()-16667*k;frame(NULL,NULL,NULL);show(1);
  if(progress==target)break;
 }
 last=start;
}
static void swipe(int dx,int dy){
 int x=400-dx/2,y=600-dy/2;
 start_touch(1,&seq,0,x,y,0);show(4);
 for(int i=1;i<=11;i++){
  double u=i/11.;double f=u*u*(2-u);
  update_touch(x+dx*f,y+dy*f,17*i);show(1);
 }
 end_touch(x+dx,y+dy,191);glide();show(43);
}
int main(void){
 wall=cairo_image_surface_create_from_png("wall.png");blur=cairo_image_surface_create_from_png("frost.png");
 now.tm_hour=9;now.tm_min=41;now.tm_year=126;now.tm_mon=11;now.tm_mday=30;mktime(&now);battery=78;mem=42;
 im=cairo_image_surface_create(1,800,1232);ctx=cairo_create(im);
 show(48);swipe(-126,0);swipe(126,0);swipe(126,0);swipe(-126,0);
 start_touch(1,&seq,0,400,210,0);show(6);end_touch(400,210,90);glide();show(40);
 swipe(-126,0);swipe(126,0);swipe(0,110);
}
