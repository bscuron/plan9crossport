// Synthetic PRIMARY owner for the private X server in snarfer.sh.
#include <X11/Xlib.h>
#include <X11/Xatom.h>
#include <stdio.h>
#include <string.h>

int
main(int argc, char **argv)
{
    Display *d = XOpenDisplay(NULL);
    if(!d || argc != 2)
        return 1;
    const char *mode = argv[1];
    Window w = XCreateSimpleWindow(d, DefaultRootWindow(d), 0, 0, 1, 1, 0, 0, 0);
    Atom utf8 = XInternAtom(d, "UTF8_STRING", False);
    Atom text = XInternAtom(d, "TEXT", False);
    XSetSelectionOwner(d, XA_PRIMARY, w, CurrentTime);
    if(XGetSelectionOwner(d, XA_PRIMARY) != w)
        return 1;
    puts("ready");
    fflush(stdout);
    for(;;) {
        XEvent ev, reply = {0};
        XNextEvent(d, &ev);
        if(ev.type == SelectionClear)
            return 0;
        if(ev.type != SelectionRequest)
            continue;
        XSelectionRequestEvent *r = &ev.xselectionrequest;
        Atom type = r->target;
        const char *value = type == utf8 ? "unicode" : "caf\351";
        if(!strcmp(mode, "empty") || (!strcmp(mode, "empty-utf8") && type == utf8))
            value = "";
        if(!strcmp(mode, "legacy") && type == utf8)
            value = NULL;
        if(!strcmp(mode, "text") && type == utf8)
            type = text;
        if(!strcmp(mode, "mislabeled") && type == utf8)
            type = XA_STRING;
        if(value)
            XChangeProperty(d, r->requestor, r->property, type, 8, PropModeReplace,
                            (const unsigned char *)value, strlen(value));
        if(strcmp(mode, "silent")) {
            reply.xselection = (XSelectionEvent){ .type = SelectionNotify, .display = d,
                .requestor = r->requestor, .selection = r->selection, .target = r->target,
                .property = value ? r->property : None, .time = r->time };
            XSendEvent(d, r->requestor, False, 0, &reply);
        }
        XFlush(d);
    }
}
