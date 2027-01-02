// Build each sheet at its resting position once, preserving its hit regions.
// During a transition only the pre-rendered ARGB layer and press overlay move.
extern int64_t gdk_frame_clock_get_frame_time(P);
extern void gtk_widget_queue_draw_area(P,int,int,int,int);
typedef struct {
 P bitmap;
 int n,key;
 Hit regions[40];
 double x,y,w,h;
} Sheet;
static Sheet sheets[6];
static int horizontal,turn,animating;
static double origin,duration;
static unsigned tick_id;
extern void gtk_widget_remove_tick_callback(P,unsigned);
static void pause_motion(void){
 if(tick_id&&area)gtk_widget_remove_tick_callback(area,tick_id);
 tick_id=0;animating=0;
}
static Hit saved[24];static int saved_n;
static void dirty(void){if(cache)cairo_surface_destroy(cache);cache=0;}
static void drop_sheet(int slot){
 if(sheets[slot].bitmap)cairo_surface_destroy(sheets[slot].bitmap);
 sheets[slot].bitmap=0;
}
static void clear_sheets(void){for(int i=1;i<=5;i++)drop_sheet(i);}
static Sheet *bake(int slot,int month){
 Sheet *s=&sheets[slot];
 int p=slot>=3?3:slot;
 int key=slot==5?0:p==3?month:p==2?instant:0;
 if(s->bitmap&&s->key==key)return s;
 drop_sheet(slot);
 s->key=key;s->w=fmin(W-30,p==1?668:510);s->h=fmin(H-20,p==1?504:p==2?426:478);
 s->x=floor((W-s->w)/2);s->y=floor((H-s->h)/2);
 int old_page=page,old_month=monthshift,old_press=pressed;
 P ctx=c;
 s->bitmap=cairo_image_surface_create(0,s->w+32,s->h+32);
 c=cairo_create(s->bitmap);setup();at(16-s->x,16-s->y);
 count=0;page=p;monthshift=month;pressed=-1;
 calendar_layer=slot==5?2:p==3?1:0;
 panel_contents(s->x,s->y,s->w,s->h);
 calendar_layer=0;
 s->n=count;memcpy(s->regions,hits,count*sizeof(Hit));
 cairo_destroy(c);c=ctx;page=old_page;monthshift=old_month;pressed=old_press;
 return s;
}
static void paint_sheet(Sheet *s,double x,double y,double opacity){
 if(opacity<=0)return;
 save();cairo_rectangle(c,x-16,y-16,s->w+32,s->h+32);cairo_clip(c);
 cairo_set_source_surface(c,s->bitmap,x-16,y-16);
 if(opacity>=1)cairo_paint(c);else cairo_paint_with_alpha(c,opacity);
 pop();
}
// Keep the glass rim and the three buttons anchored. Slide two disjoint
// rectangular viewports for the calendar title and grid. No double text.
static void month_view(Sheet *s,Sheet *other,int x,int y,int w,int h,double fraction){
 int dx=-turn*(int)round(w*fraction);
 save();cairo_rectangle(c,x,y,w,h);cairo_clip(c);
 save();cairo_rectangle(c,x+dx,y,w,h);cairo_clip(c);paint_sheet(s,s->x+dx,s->y,1);pop();
 dx+=turn*w;
 save();cairo_rectangle(c,x+dx,y,w,h);cairo_clip(c);paint_sheet(other,other->x+dx,other->y,1);pop();
 pop();
}
static void panel(void){
 Sheet *s=bake(page,monthshift);
 pw=s->w;ph=s->h;
 double f=1-progress;
 double offset=slide*f*(horizontal?154:128);
 px=s->x+round(horizontal?offset:0);py=s->y+round(horizontal?0:offset);
 Sheet *frame_sheet=page==3?bake(5,0):NULL;
 if(turn){
  px=s->x;py=s->y;
  Sheet *next=bake(4,monthshift+turn);
  paint_sheet(frame_sheet,px,py,1);
  month_view(s,next,px+20,py+20,pw-208,44,f);
  month_view(s,next,px+20,py+76,pw-40,ph-86,f);
 }else{
  if(frame_sheet)paint_sheet(frame_sheet,px,py,progress);
  paint_sheet(s,px,py,progress);
 }
 if(frame_sheet)s=frame_sheet;
 count=s->n;
 for(int i=0;i<count;i++){
  Hit h=s->regions[i];h.x+=px-s->x;h.y+=py-s->y;hits[i]=h;
 }
}
static void render(P ctx,int width,int height){
 if(W!=width||H!=height){abort_track();dirty();clear_sheets();W=width;H=height;}
 if(W<300||H<180)return;
 if(!cache){
  int hold=pressed;pressed=-1;
  cache=cairo_image_surface_create(1,W,H);c=cairo_create(cache);setup();count=0;home();saved_n=count;memcpy(saved,hits,count*sizeof(Hit));cairo_destroy(c);
  pressed=hold;
 }
 c=ctx;setup();cairo_set_source_surface(c,cache,0,0);cairo_paint(c);count=0;
 if(page)panel();else{count=saved_n;memcpy(hits,saved,count*sizeof(Hit));}
 if(pressed>=0&&touch.live&&!touch.drag){
  for(int i=0;i<count;i++){
   Hit h=hits[i];
   if(h.id==pressed&&ox>=h.x&&ox<h.x+h.w&&oy>=h.y&&oy<h.y+h.h){
    rect(h.x+2,h.y+2,h.w-4,h.h-4,18,white,.17);break;
   }
  }
 }
 draw_touch();
 if(g_get_monotonic_time()<toast){rect(W/2-178,12,356,46,23,0x061536,.95);label(msg,W/2,35,16);}
}
static int draw(P widget,P ctx,P data){(void)data;render(ctx,gtk_widget_get_allocated_width(widget),gtk_widget_get_allocated_height(widget));return 1;}
static void queue(void){if(area)gtk_widget_queue_draw(area);}
static void queue_sheet(void){
 if(!area)return;
 int w=710+(horizontal?310:0),h=554+(horizontal?0:258);
 gtk_widget_queue_draw_area(area,(W-w)/2,(H-h)/2,w,h);
}
static void queue_ring(double x,double y){
 if(area)gtk_widget_queue_draw_area(area,(int)x-25,(int)y-25,51,51);
}
static void complete(void){
 if(turn){
  if(!target){
   monthshift+=turn;
   Sheet t=sheets[3];sheets[3]=sheets[4];sheets[4]=t;
  }
  turn=0;progress=target=1;page=3;
 }else{progress=target;if(!target)page=0;}
}
static int frame(P w,P clock,P unused){
 (void)w;(void)unused;
 int64_t tm=clock?gdk_frame_clock_get_frame_time(clock):g_get_monotonic_time();
 double u=fmin(1.,fmax(0.,(tm-last)/1000.)/fmax(1.,duration));
 // Cubic Hermite. No discontinuity in position at release or speed at rest.
 double a=touch.live?0:release_slope;
 double f=u*(a+u*(3-2*a+u*(a-2)));
 progress=origin+(target-origin)*f;
 if(instant||u>=1.){complete();animating=0;tick_id=0;}
 queue_sheet();return animating;
}
static void settle(int p){
 if(p){page=p;if(p!=3)monthshift=0;}
 target=!!p;origin=progress;last=g_get_monotonic_time();
 double rem=fabs(target-origin);
 duration=100+(turn?190:target?145:105)*rem;
 release_slope=1.1;
 if(touch.drag && !touch.edge && !touch.live){
  release_slope=fmin(2.25,fmax(.15,release_speed*(target?1:-1)*duration/fmax(rem,.02)));
 }
 if(instant||rem<.001){pause_motion();complete();queue();return;}
 if(!animating&&area){animating=1;tick_id=gtk_widget_add_tick_callback(area,frame,0,0);}
}
static void go(int p){
 abort_track();
 if(turn){turn=0;progress=1;target=1;}
 touch.drag=0;horizontal=0;
 if(p){slide=p==2?-1:1;monthshift=0;}
 settle(p);
}
