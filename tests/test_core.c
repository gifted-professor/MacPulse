#include "mp_core.h"
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

static mp_engine_t engine;

int main(void) {
    mp_engine_t *e = &engine;
    assert(mp_tick(e, MP_SAMPLE_PROCS) == MP_SAMPLE_PROCS);
    assert(e->host_port == MACH_PORT_NULL && e->timebase.denom);
    assert(e->top_mem_count && e->volume_count == 0 && e->nic_count == 0);
    mp_engine_destroy(e);
    assert(mp_engine_init(e) == 0);
    uint64_t cpu = e->cpu.history_version, net = e->net.history_version;
    for (int i = 0; i < 30; i++) mp_tick(e, MP_SAMPLE_STEADY);
    assert(cpu == e->cpu.history_version && net == e->net.history_version);
    const struct timespec dt = {0, 215000000};
    nanosleep(&dt, NULL);
    mp_tick(e, MP_SAMPLE_FULL);
    assert(cpu + 1 == e->cpu.history_version && net + 1 == e->net.history_version);
    mp_reset_rates(e, MP_SAMPLE_NETWORK);
    assert(!e->net_primed && e->cpu_primed && e->net.rx_bps == 0);
    mp_tick(e, MP_SAMPLE_NETWORK);
    assert(e->net_primed && e->net.history_version == net + 1);
    mp_engine_destroy(e);
    mp_engine_destroy(e);

    memset(e, 0, sizeof *e);
    e->volume_count = 1;
    e->volumes[0].is_system_root = true;
    e->mem.total_bytes = 100;
    int combinations = 0;
    const int pressure[] = {1, 2, 4};
    const float loads[] = {0, 69.9f, 70, 87.9f, 88, 100};
    for (int disk = 0; disk < 3; disk++)
    for (int temp = 0; temp <= 3; temp++)
    for (int p = 0; p < 3; p++)
    for (int used = 84; used <= 85; used++)
    for (int swap = 11; swap <= 12; swap++)
    for (int i = 0; i < 6; i++) {
        e->volumes[0].status = (mp_health_level_t)disk;
        e->thermal = (mp_thermal_t)temp;
        e->mem.pressure = (mp_pressure_t)pressure[p];
        e->mem.used_bytes = used;
        e->mem.swap_used_bytes = (uint64_t)swap << 30;
        e->cpu.total_pct = loads[i];
        mp_health_t h;
        mp_compute_health(e, &h);
        const char *title = disk == 2 ? "主盘空间不足" :
            p == 2 ? "内存非常紧张" : loads[i] >= 88 ? "CPU 满载运行" : temp == 3 ? "设备温度过高" :
            disk == 1 ? "主盘空间偏紧" : (p == 1 || used == 85) ? "内存占用偏高" :
            swap == 12 ? "Swap 交换偏高" : loads[i] >= 70 ? "CPU 负载较高" : temp == 2 ? "设备温度偏高" : "运行流畅";
        assert(strcmp(h.title, title) == 0 && h.detail[0]);
        assert(mp_health_level(e) == h.level);
        combinations++;
    }
    char buf[64];
    int len = mp_fmt_uptime(90000, buf, sizeof buf);
    assert(len == mp_fmt_uptime(90000, NULL, 0));
    assert(len == mp_fmt_uptime(90000, buf, 4) && !strcmp(buf, "1"));
    mp_fmt_speed(INFINITY, buf, sizeof buf);
    assert(!strcmp(buf,"0 B/s"));
    mp_fmt_speed(-0.0, buf, sizeof buf);
    assert(!strcmp(buf,"0 B/s"));
    printf("PASS %d health combinations, formatter, process-only engine, sampling cadence, reset\n", combinations);
}
