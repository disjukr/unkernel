// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Jeremy Su
#define _GNU_SOURCE
#include <setjmp.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <ucontext.h>
#include <unistd.h>
#include <sys/syscall.h>
static sigjmp_buf restart;
static volatile int signo,code;
static volatile uint32_t pc,vector,error,addr;
static const int32_t bounds[2]={-2,2};
static uint16_t test_selector;
static uint8_t segment_data[512];
struct user_desc {uint32_t entry,base,limit,flags;};

static void handler(int sig,siginfo_t *si,void *ctx) {
    __asm__ volatile("xorl %%eax,%%eax; movw %%ax,%%fs" : : : "eax");
    const ucontext_t *uc=ctx;signo=sig;code=si->si_code;addr=(uintptr_t)si->si_addr;
    pc=uc->uc_mcontext.gregs[REG_EIP];vector=uc->uc_mcontext.gregs[REG_TRAPNO];error=uc->uc_mcontext.gregs[REG_ERR];
    siglongjmp(restart,1);
}
#define OP(name,asmcode) __attribute__((noinline)) static void name(void){__asm__ volatile(asmcode : : "m"(bounds) : "eax","cc","memory");}
OP(bound_ok,"mov $2,%%eax; bound %%eax,%0")
OP(bound_bad,"mov $3,%%eax; bound %%eax,%0")
OP(into_ok,"xor %%eax,%%eax; into")
OP(into_bad,"mov $0x7fffffff,%%eax; add $1,%%eax; into")
OP(syscall32,".byte 0x0f,0x05") OP(sysret32,".byte 0x0f,0x07") OP(sysexit32,".byte 0x0f,0x35")
OP(int1,".byte 0x66,0xf1") OP(int3,".byte 0x66,0xcc") OP(ud2,"ud2") OP(halt,"hlt")
#define SEG(name,offset,instruction) __attribute__((noinline)) static void name(void){__asm__ volatile("movw %0,%%fs; movl $" #offset ",%%eax; " instruction : : "m"(test_selector) : "eax","memory");}
SEG(segment_ok,12,"movl %%fs:(%%eax),%%eax")
SEG(segment_cross,13,"movl %%fs:(%%eax),%%eax")
SEG(segment_simd,8,"movdqu %%fs:(%%eax),%%xmm0")
SEG(segment_readonly,0,"movl %%eax,%%fs:(%%eax)")
SEG(segment_expand_ok,256,"movl %%fs:(%%eax),%%eax")
SEG(segment_expand_bad,255,"movl %%fs:(%%eax),%%eax")
__attribute__((noinline)) static void segment_null(void){__asm__ volatile("xorl %%eax,%%eax; movw %%ax,%%fs; movl %%fs:(%%eax),%%eax" : : : "eax","memory");}
__attribute__((noinline)) static void segment_invalid(void){__asm__ volatile("movl $0xffff,%%eax; movw %%ax,%%fs" : : : "eax","memory");}
int main(void) {
    struct sigaction sa={.sa_sigaction=handler,.sa_flags=SA_SIGINFO};sigemptyset(&sa.sa_mask);
    sigaction(SIGSEGV,&sa,0);sigaction(SIGILL,&sa,0);sigaction(SIGTRAP,&sa,0);sigaction(SIGFPE,&sa,0);sigaction(SIGBUS,&sa,0);
    const struct{const char*name;void(*fn)(void);} cases[]={
        {"bound-ok",bound_ok},{"bound-bad",bound_bad},{"into-ok",into_ok},{"into-bad",into_bad},
        {"syscall",syscall32},{"sysret",sysret32},{"sysexit",sysexit32},{"int1",int1},{"int3",int3},{"ud2",ud2},{"hlt",halt},
    };
    for(unsigned i=0;i<sizeof(cases)/sizeof(cases[0]);i++) {
        signo=code=pc=vector=error=addr=0;
        if(!sigsetjmp(restart,1))cases[i].fn();
        unsigned kind=addr==0?0:addr==pc?1:2;
        printf("fault-audit: %s sig=%d code=%d addr-kind=%u pc-offset=%u vector=%u err=%u\n",cases[i].name,signo,code,kind,signo?pc-(uintptr_t)cases[i].fn:0,vector,error);
    }
    struct user_desc tls={UINT32_MAX,(uintptr_t)segment_data,15,0x41};
    if(syscall(SYS_set_thread_area,&tls))return 2;
    test_selector=(tls.entry<<3)|3;
    const struct{const char*name;void(*fn)(void);uint32_t limit,flags;} segments[]={
        {"segment-ok",segment_ok,15,0x41},{"segment-cross",segment_cross,15,0x41},
        {"segment-simd",segment_simd,15,0x41},{"segment-readonly",segment_readonly,15,0x49},
        {"segment-expand-ok",segment_expand_ok,255,0x43},{"segment-expand-bad",segment_expand_bad,255,0x43},
        {"segment-null",segment_null,15,0x41},{"segment-invalid",segment_invalid,15,0x41},
    };
    for(unsigned i=0;i<sizeof(segments)/sizeof(segments[0]);i++) {
        tls.limit=segments[i].limit;tls.flags=segments[i].flags;
        if(syscall(SYS_set_thread_area,&tls))return 3;
        signo=code=pc=vector=error=addr=0;
        if(!sigsetjmp(restart,1))segments[i].fn();
        __asm__ volatile("xorl %%eax,%%eax; movw %%ax,%%fs" : : : "eax");
        unsigned kind=addr==0?0:addr==pc?1:2;
        printf("fault-audit: %s sig=%d code=%d addr-kind=%u pc-offset=%u vector=%u err=%u\n",segments[i].name,signo,code,kind,signo?pc-(uintptr_t)segments[i].fn:0,vector,error);
    }
    puts("fault-audit: 0 failure(s)");return 0;
}
