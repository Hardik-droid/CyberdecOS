static void unpress(void){
 if(pressed>=0)queue();
 pressed=-1;
}
static void finish_track(void){
 if(touch.native)ignore_mouse_until=g_get_monotonic_time()+90000;
 unpress();touch.live=0;
 if(touch.edge&&strip&&area)gtk_widget_queue_draw(strip);
 queue();
}
static void abort_track(void){
 if(!touch.live)return;
 int rollback=(touch.drag||touch.resume)&&!touch.edge;
 finish_track();
 if(rollback)settle(touch.resume?touch.preferred:touch.from);
}
static void start_touch(int native,P seq,int edge,double x,double y,unsigned ms){
 if(touch.live){
  if(touch.native && native && seq!=touch.seq){
   // Never let a second contact launch the item under the first.
   touch.blocked=1;unpress();queue();return;
  }
  if(touch.native&&!native)return;
  abort_track();
 }
 // Re-grab a moving panel at its last painted position. A tap on a
 // moving surface only resumes the transition, never launches a shortcut.
 int resume=!edge && (animating || progress!=target);
 if(resume && (turn||!page))return;
 if(!edge && !count)return;
 if(resume)pause_motion();
 ox=x;oy=y;
 touch=(Track){.live=1,.native=native,.seq=seq,.start=ms,.x=x,.y=y,.from=page,.edge=edge,.resume=resume,.base=progress,.preferred=target?page:0,
  .outside=page&&(x<px||y<py||x>px+pw||y>py+ph)};
 touch.initial=pressed=edge?-1:locate(x,y);
 if(!resume&&!edge)horizontal=0;
 release_speed=0;touch.sample=ms;
 if(edge&&area)gtk_widget_queue_draw(strip);
 queue();
}
static void update_touch(double x,double y,unsigned ms){
 if(touch.blocked)return;
 double dx=x-ox,dy=y-oy,ax=fabs(dx),ay=fabs(dy);
 double old=progress;
 if(!touch.edge){queue_ring(touch.x,touch.y);queue_ring(x,y);}
 touch.x=x;touch.y=y;touch.far=fmax(touch.far,fmax(ay,ax));
 if(touch.far>16)unpress();
 if(!touch.drag){
  if(touch.resume){
   if(horizontal?(ax<15||ax<=ay*1.35):(ay<12||ay<=ax*1.15))return;
  }else if(ax>=15 && ax>ay*1.35 && !touch.edge)horizontal=1;
  else if(ay<12 || ay<=ax*1.15)return;
  touch.drag=(horizontal?dx:dy)<0?-1:1;unpress();
  if(!touch.edge&&!touch.resume){
   if(!touch.from)page=touch.drag<0?1:2;
   if(touch.from==3&&horizontal)turn=-touch.drag;
   slide=touch.from?touch.drag:-touch.drag;
  }
 }
 if(!touch.edge&&!instant){
  double travel=turn?340:horizontal?154:128;
  double distance=(horizontal?dx:dy)*touch.drag;
  double part=fmin(1.,fmax(0.,(distance-(horizontal?12:9))/travel));
  if(touch.resume)progress=fmax(0.,fmin(1.,touch.base-part*slide*touch.drag));
  else progress=touch.from?1-part:part;
  unsigned dt=ms-touch.sample;
  if(dt>0 && (old!=progress||dt>25)){
   release_speed=dt>90?0:.4*release_speed+.6*(progress-old)/dt;
   touch.sample=ms;
  }
  queue_sheet();
 }
}
static void end_touch(double x,double y,unsigned ms){
 update_touch(x,y,ms);
 double dy=y-oy,dx=fabs(x-ox);
 unsigned elapsed=ms-touch.start;
 double along=horizontal?x-ox:dy;
 int enough=fabs(along)>=(horizontal?48:40) || (elapsed<=240 && fabs(along)>=(horizontal?30:24));
 int swipe=touch.drag && along*touch.drag>0 && enough && (horizontal?dx>fabs(dy)*1.15:fabs(dy)>dx*1.05);
 int tap=!touch.drag&&touch.far<=16;
 int id=pressed;
 finish_track();
 if(touch.resume){
  int dest=touch.preferred;
  if(!touch.blocked&&swipe)dest=touch.drag==slide?0:touch.from;
  settle(dest);return;
 }
 if(touch.blocked){if(touch.drag&&!touch.edge)settle(touch.from);return;}
 if(touch.edge){
  if(tap||(swipe&&dy<0))run("/usr/local/bin/cyberdeck-home-action home");
  return;
 }
 if(touch.drag){
  settle(swipe?(touch.from?0:(along<0?1:2)):touch.from);
 }else if(tap && touch.outside && (x<px||y<py||x>px+pw||y>py+ph)){
  go(0);
 }else if(tap && id>=0 && locate(x,y)==id){
  activate(id);
 }
}
static int input(P widget,P event,P data){
 (void)data;
 int kind=gdk_event_get_event_type(event);
 int native=kind>=EV_BEGIN&&kind<=EV_CANCEL;
 int edge=strip&&widget==strip;
 P seq=native?gdk_event_get_event_sequence(event):NULL;
 if(!native){
  if(kind!=EV_DOWN&&kind!=EV_UP&&kind!=EV_MOVE)return 0;
  if(kind!=EV_MOVE){unsigned button;if(!gdk_event_get_button(event,&button)||button!=1)return 0;}
  if((touch.live&&touch.native)||g_get_monotonic_time()<ignore_mouse_until)return 1;
 }
 int begin=kind==EV_BEGIN||kind==EV_DOWN;
 if(!begin&&(!touch.live||touch.native!=native||seq!=touch.seq||touch.edge!=edge))return native;
 if(kind==EV_CANCEL){abort_track();return 1;}
 double x,y;
 if(!gdk_event_get_coords(event,&x,&y)||!isfinite(x)||!isfinite(y)){abort_track();return 1;}
 unsigned ms=gdk_event_get_time(event);
 if(begin)start_touch(native,seq,edge,x,y,ms);
 else if(kind==EV_UPDATE||kind==EV_MOVE)update_touch(x,y,ms);
 else end_touch(x,y,ms);
 return 1;
}
static void bind_input(P w){
 gtk_widget_add_events(w,MASK_MOVE|MASK_DOWN|MASK_UP|MASK_TOUCH);
 connect(w,"touch-event",input);connect(w,"button-press-event",input);
 connect(w,"motion-notify-event",input);connect(w,"button-release-event",input);
}
static int lost_grab(P w,P e,P data){
 (void)w;(void)e;(void)data;abort_track();return 0;
}
// A small independent layer surface is only visible while another app owns focus.
// Labwc keeps the rest of the application's input region intact.
extern int gtk_layer_is_supported(void),gtk_window_is_active(P);
extern void gtk_layer_init_for_window(P),gtk_layer_set_layer(P,int),gtk_layer_set_anchor(P,int,int),gtk_layer_set_keyboard_mode(P,int),gtk_layer_set_namespace(P,const char*),gtk_widget_set_size_request(P,int,int),gtk_widget_hide(P);
static int strip_draw(P w,P ctx,P data){
 (void)data;c=ctx;double mid=gtk_widget_get_allocated_width(w)/2.;
 color(0x0c1434,1);cairo_paint(c);rect(mid-49,14,98,5,2.5,touch.live?0x70ffe0:white,.93);return 1;
}
static void focus_changed(P w,P prop,P data){
 (void)prop;(void)data;if(!gtk_window_is_active(w)||touch.edge)abort_track();
 if(!handle)return;
 if(gtk_window_is_active(w))gtk_widget_hide(handle);
 else gtk_widget_show_all(handle);
}
static void init_strip(void){
 if(gtk_layer_is_supported()){
  handle=gtk_window_new(0);gtk_layer_init_for_window(handle);
  gtk_layer_set_namespace(handle,"aurora-home-handle");
  gtk_layer_set_layer(handle,2); // top, nonexclusive
  gtk_layer_set_anchor(handle,3,1); // bottom
  gtk_layer_set_keyboard_mode(handle,0);
  strip=gtk_drawing_area_new();gtk_widget_set_size_request(strip,166,34);
  gtk_container_add(handle,strip);bind_input(strip);connect(strip,"draw",strip_draw);
 }
 connect(win,"notify::is-active",focus_changed);
 connect(area,"grab-broken-event",lost_grab);
}
