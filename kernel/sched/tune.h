
#ifdef CONFIG_SCHED_TUNE

#include <linux/reciprocal_div.h>

/*
 * System energy normalization constants
 */
struct target_nrg {
	unsigned long min_power;
	unsigned long max_power;
	struct reciprocal_value rdiv;
};

int schedtune_cpu_boost_with(int cpu, struct task_struct *p);
int schedtune_task_boost(struct task_struct *tsk);

int schedtune_prefer_idle(struct task_struct *tsk);

void schedtune_enqueue_task(struct task_struct *p, int cpu);
void schedtune_dequeue_task(struct task_struct *p, int cpu);

#else /* CONFIG_SCHED_TUNE */

#define schedtune_cpu_boost_with(cpu, p)  0
#define schedtune_task_boost(tsk) 0

#define schedtune_prefer_idle(tsk) 0

#define schedtune_enqueue_task(task, cpu) do { } while (0)
#define schedtune_dequeue_task(task, cpu) do { } while (0)

#ifdef CONFIG_SCHED_WALT
/*
 * schedutil takes its load from stune_util() when WALT is enabled. Without
 * schedtune it must still get the WALT load (and fill @walt_load): the old
 * fallback returned the PELT signal instead, which left walt_load->ws, nl
 * and pl at zero. sugov_calc_avg_cap() then never ran, avg_cap stayed 0 and
 * sugov_walt_adjust() treated every CPU as "high load", which pinned idle
 * clusters at their maximum frequency.
 */
#define stune_util(cpu, other_util, walt_load)				\
	uclamp_rq_util_with(cpu_rq(cpu),				\
			    min_t(unsigned long, SCHED_CAPACITY_SCALE,	\
				  cpu_util_freq(cpu, walt_load) +	\
				  (other_util)),			\
			    NULL)
#else
#define stune_util(cpu, other_util, walt_load) cpu_util_cfs(cpu_rq(cpu))
#endif
#endif /* CONFIG_SCHED_TUNE */
