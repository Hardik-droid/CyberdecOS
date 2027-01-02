// One gesture owner across native Wayland touch and mouse emulation.
// Use GDK logical coordinates as delivered. Goodix axes are already mapped.
enum { EV_MOVE=3, EV_DOWN=4, EV_UP=7, EV_BEGIN=37, EV_UPDATE, EV_END, EV_CANCEL };
enum { MASK_MOVE=1<<2, MASK_DOWN=1<<8, MASK_UP=1<<9, MASK_TOUCH=1<<22 };
extern int gdk_event_get_event_type(P),gdk_event_get_button(P,unsigned*);
extern unsigned gdk_event_get_time(P);
extern P gdk_event_get_event_sequence(P);
typedef struct {
 P seq;
 int live,native,from,drag,blocked,edge,initial,outside;
 unsigned start,sample;
 int resume,preferred;
 double x,y,far,base;
} Track;
static Track touch;
static int slide=1;
static P handle,strip;
static int64_t ignore_mouse_until;
static void abort_track(void);
static void settle(int p);
static void draw_touch(void){
 if(!touch.live||touch.edge||touch.blocked)return;
 color(white,.19);dot(touch.x,touch.y,20);
 color(white,.82);cairo_arc(c,touch.x,touch.y,17,0,2*PI);stroke(2);
}
