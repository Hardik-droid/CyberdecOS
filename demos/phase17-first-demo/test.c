#define main shell_main
#include "desk.c"
#undef main
#include <assert.h>
int main(void){
 wall=cairo_image_surface_create_from_png("wall.png");blur=cairo_image_surface_create_from_png("frost.png");
 now.tm_mday=31;now.tm_mon=11;now.tm_year=126;now.tm_hour=23;now.tm_min=59;mktime(&now);
 int sizes[][2]={{800,1232},{1280,752},{800,912},{1280,507}};
 for(int j=0;j<4;j++){
  int w=sizes[j][0],h=sizes[j][1];
  P im=cairo_image_surface_create(1,w,h),ctx=cairo_create(im);
  for(page=0;page<4;page++){
   progress=1;render(ctx,w,h);
   if(page==1)assert(count==13);
   if(page==0)assert(count>=7);
   for(int i=0;i<count;i++){
    Hit q=hits[i];assert(q.w>=44&&q.h>=44);
    assert(q.x>=0&&q.x+q.w<=w&&q.y>=0&&q.y+q.h<=h);
    assert(locate(q.x+q.w/2,q.y+q.h/2)==q.id);
   }
  }
  cairo_destroy(ctx);cairo_surface_destroy(im);
 }
 puts("16 viewport and panel combinations passed");
}
