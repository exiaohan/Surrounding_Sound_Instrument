#include "serial_command.h"
#include <string.h>
static int number(const char *s,uint32_t *value) {
    uint32_t n=0,d;
    if(!*s) return 0;
    while(*s) {
        if(*s<'0' || *s>'9') return 0;
        d=(uint32_t)(*s++-'0');
        if(n>(0xffffffffUL-d)/10UL) return 0;
        n=n*10UL+d;
    }
    *value=n; return 1;
}
static PlayerCommand parse(char *line) {
    PlayerCommand cmd={CMD_INVALID,0};
    char *s=line,*end,*arg;
    while(*s==' ' || *s=='\t') ++s;
    end=s+strlen(s);
    while(end>s && (end[-1]==' ' || end[-1]=='\t')) --end;
    *end=0;
    if(!*s) { cmd.kind=CMD_NONE; return cmd; }
    for(end=s;*end;end++) if(*end>='a' && *end<='z') *end=(char)(*end-'a'+'A');
    if(number(s,&cmd.value)) { if(cmd.value) cmd.kind=CMD_SELECT; return cmd; }
    arg=s;
    while(*arg && *arg!=' ' && *arg!='\t') ++arg;
    if(*arg) {
        *arg++=0; while(*arg==' ' || *arg=='\t') ++arg;
        if((!strcmp(s,"V") || !strcmp(s,"VOL")) && number(arg,&cmd.value) && cmd.value<=15)
            cmd.kind=CMD_VOLUME;
        return cmd;
    }
    if(!strcmp(s,"+")) cmd.kind=CMD_UP;
    else if(!strcmp(s,"-")) cmd.kind=CMD_DOWN;
    else if(!strcmp(s,"P") || !strcmp(s,"PAUSE")) cmd.kind=CMD_PAUSE;
    else if(!strcmp(s,"C") || !strcmp(s,"RESUME") || !strcmp(s,"PLAY")) cmd.kind=CMD_RESUME;
    else if(!strcmp(s,"R") || !strcmp(s,"REPLAY")) cmd.kind=CMD_REPLAY;
    else if(!strcmp(s,"L") || !strcmp(s,"LIST")) cmd.kind=CMD_LIST;
    else if(!strcmp(s,"S") || !strcmp(s,"STATUS")) cmd.kind=CMD_STATUS;
    else if(!strcmp(s,"H") || !strcmp(s,"HELP") || !strcmp(s,"?")) cmd.kind=CMD_HELP;
    return cmd;
}
void serial_command_reset(CommandInput *input) { memset(input,0,sizeof(*input)); }
PlayerCommand serial_command_feed(CommandInput *input,int ch) {
    PlayerCommand cmd={CMD_NONE,0};
    if(ch==-2) { input->length=0; input->discard=1; cmd.kind=CMD_OVERFLOW; return cmd; }
    if(ch<0) return cmd;
    if(ch=='\r' || ch=='\n') {
        if(!input->discard) { input->line[input->length]=0; cmd=parse(input->line); }
        input->length=0; input->discard=0; return cmd;
    }
    if(input->discard) return cmd;
    if(ch==8 || ch==127) { if(input->length) --input->length; return cmd; }
    if((ch<32 && ch!='\t') || ch>126) {
        input->length=0; input->discard=1; cmd.kind=CMD_INVALID; return cmd;
    }
    if(input->length>=sizeof(input->line)-1) {
        input->length=0; input->discard=1; cmd.kind=CMD_TOO_LONG; return cmd;
    }
    input->line[input->length++]=(char)ch; return cmd;
}
