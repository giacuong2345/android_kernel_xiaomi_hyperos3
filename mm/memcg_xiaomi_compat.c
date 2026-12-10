// SPDX-License-Identifier: GPL-2.0
/*
 * Subset of the Xiaomi "mctrl" / "xswapd" memcg controls used by newer
 * HyperOS memory services (ProcessMemoryCleaner, MiuiMemcgSwapService),
 * implemented on top of the kernel's own memcg reclaim.
 *
 * memory.mctrl.comp_ratio  (rw) 0..100
 *	Share of the group's anonymous memory (resident + swapped) that may
 *	live in swap/zram. Used as the default target of xswapd.reclaim.
 *
 * memory.xswapd.reclaim    (w)  "type [target_MiB [window_MiB]]"
 *	type 0/1: reclaim anonymous pages (to zram), 2/3: file pages.
 *	target 0 (or missing): for anon, the comp_ratio budget; for file,
 *	all file pages of the group. window: pages per reclaim call,
 *	default and maximum 4 MiB. The request runs synchronously and stops
 *	on target, no progress, a fatal signal or after 5 seconds.
 */

#include <linux/cgroup.h>
#include <linux/jiffies.h>
#include <linux/memcontrol.h>
#include <linux/mm.h>
#include <linux/sched/signal.h>
#include <linux/swap.h>

#define XSWAPD_WINDOW_MAX	(4UL << (20 - PAGE_SHIFT))	/* 4 MiB */
#define XSWAPD_TARGET_MAX	(4096UL << (20 - PAGE_SHIFT))	/* 4 GiB */
#define XSWAPD_TIMEOUT		(5 * HZ)

static unsigned long memcg_lru_pages(struct mem_cgroup *memcg,
				     unsigned int lru_mask)
{
	unsigned long nr = 0;
	int nid;

	for_each_node_state(nid, N_MEMORY)
		nr += mem_cgroup_node_nr_lru_pages(memcg, nid, lru_mask);

	return nr;
}

static u64 mctrl_comp_ratio_read(struct cgroup_subsys_state *css,
				 struct cftype *cft)
{
	return READ_ONCE(mem_cgroup_from_css(css)->mctrl_comp_ratio);
}

static int mctrl_comp_ratio_write(struct cgroup_subsys_state *css,
				  struct cftype *cft, u64 val)
{
	if (val > 100)
		return -EINVAL;

	WRITE_ONCE(mem_cgroup_from_css(css)->mctrl_comp_ratio, val);
	return 0;
}

static unsigned long anon_budget(struct mem_cgroup *memcg)
{
	unsigned long anon = memcg_lru_pages(memcg, LRU_ALL_ANON);
	unsigned long swapped = 0;
	unsigned long budget;

#ifdef CONFIG_MEMCG_SWAP
	swapped = memcg_page_state(memcg, MEMCG_SWAP);
#endif
	budget = (anon + swapped) / 100 * READ_ONCE(memcg->mctrl_comp_ratio);

	return budget > swapped ? budget - swapped : 0;
}

static ssize_t xswapd_reclaim_write(struct kernfs_open_file *of, char *buf,
				    size_t nbytes, loff_t off)
{
	struct mem_cgroup *memcg = mem_cgroup_from_css(of_css(of));
	unsigned int type;
	unsigned long target_mb = 0, window_mb = 0;
	unsigned long target, window, avail, done = 0;
	unsigned long deadline = jiffies + XSWAPD_TIMEOUT;
	bool anon;
	int n;

	n = sscanf(strstrip(buf), "%u %lu %lu", &type, &target_mb, &window_mb);
	if (n < 1 || type > 3)
		return -EINVAL;
	if (target_mb > (XSWAPD_TARGET_MAX >> (20 - PAGE_SHIFT)))
		target_mb = XSWAPD_TARGET_MAX >> (20 - PAGE_SHIFT);
	if (window_mb > (XSWAPD_WINDOW_MAX >> (20 - PAGE_SHIFT)))
		window_mb = XSWAPD_WINDOW_MAX >> (20 - PAGE_SHIFT);

	anon = type <= 1;
	if (anon && get_nr_swap_pages() <= 0)
		return nbytes;

	avail = memcg_lru_pages(memcg, anon ? LRU_ALL_ANON : LRU_ALL_FILE);
	if (target_mb)
		target = target_mb << (20 - PAGE_SHIFT);
	else
		target = anon ? anon_budget(memcg) : avail;
	target = min(target, avail);
	window = window_mb ? window_mb << (20 - PAGE_SHIFT) : XSWAPD_WINDOW_MAX;

	if (!target)
		return nbytes;

	/* one request per group at a time */
	if (test_and_set_bit(0, &memcg->xswapd_busy))
		return -EBUSY;

	while (done < target) {
		unsigned long got;

		if (fatal_signal_pending(current) ||
		    time_after(jiffies, deadline))
			break;

		got = mem_cgroup_reclaim_type(memcg,
					      min(window, target - done), anon);
		if (!got)
			break;
		done += got;
		cond_resched();
	}

	clear_bit(0, &memcg->xswapd_busy);

	return nbytes;
}

static struct cftype memcg_xiaomi_files[] = {
	{
		.name = "mctrl.comp_ratio",
		.read_u64 = mctrl_comp_ratio_read,
		.write_u64 = mctrl_comp_ratio_write,
	},
	{
		.name = "xswapd.reclaim",
		.write = xswapd_reclaim_write,
	},
	{ }	/* terminate */
};

static int __init memcg_xiaomi_compat_init(void)
{
	if (mem_cgroup_disabled())
		return 0;

	return cgroup_add_legacy_cftypes(&memory_cgrp_subsys,
					 memcg_xiaomi_files);
}
subsys_initcall(memcg_xiaomi_compat_init);
