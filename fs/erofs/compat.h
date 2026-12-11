/* SPDX-License-Identifier: GPL-2.0-only */
/*
 * Compatibility helpers for running the Linux 6.6 EROFS code on this
 * 4.19 Android kernel. Only what EROFS needs is provided here.
 */
#ifndef __EROFS_COMPAT_H
#define __EROFS_COMPAT_H

#include <linux/fs.h>
#include <linux/blkdev.h>
#include <linux/highmem.h>
#include <linux/kobject.h>
#include <linux/lockref.h>
#include <linux/sched/mm.h>
#include <linux/uio.h>

#ifdef CONFIG_HIGHMEM
#error "EROFS compat layer assumes no highmem (arm64)"
#endif

/* without highmem every page has a permanent kernel mapping */
static inline void *kmap_local_page(struct page *page)
{
	return page_address(page);
}

static inline void __kunmap_local(const void *addr) { }
#define kunmap_local(addr)	__kunmap_local(addr)

static inline void memcpy_to_page(struct page *page, size_t offset,
				  const char *from, size_t len)
{
	char *to = kmap_local_page(page);

	VM_BUG_ON(offset + len > PAGE_SIZE);
	memcpy(to + offset, from, len);
	flush_dcache_page(page);
	kunmap_local(to);
}

static inline void memcpy_from_page(char *to, struct page *page,
				    size_t offset, size_t len)
{
	char *from = kmap_local_page(page);

	VM_BUG_ON(offset + len > PAGE_SIZE);
	memcpy(to, from + offset, len);
	kunmap_local(from);
}

static inline struct timespec64 inode_get_ctime(const struct inode *inode)
{
	return inode->i_ctime;
}

static inline struct timespec64 inode_set_ctime(struct inode *inode,
						time64_t sec, long nsec)
{
	inode->i_ctime.tv_sec = sec;
	inode->i_ctime.tv_nsec = nsec;
	return inode->i_ctime;
}

static inline void mapping_set_large_folios(struct address_space *mapping) { }

static inline bool lockref_is_dead(const struct lockref *l)
{
	return __lockref_is_dead(l);
}

/* 6.7-style block device handles on top of blkdev_get_by_path() */
struct bdev_handle {
	struct block_device *bdev;
	fmode_t mode;
};

static inline struct bdev_handle *bdev_open_by_path(const char *path,
						    fmode_t mode, void *holder)
{
	struct bdev_handle *handle;
	struct block_device *bdev;

	handle = kmalloc(sizeof(*handle), GFP_KERNEL);
	if (!handle)
		return ERR_PTR(-ENOMEM);
	bdev = blkdev_get_by_path(path, mode | FMODE_EXCL, holder);
	if (IS_ERR(bdev)) {
		kfree(handle);
		return ERR_CAST(bdev);
	}
	handle->bdev = bdev;
	handle->mode = mode | FMODE_EXCL;
	return handle;
}

static inline void bdev_release(struct bdev_handle *handle)
{
	blkdev_put(handle->bdev, handle->mode);
	kfree(handle);
}

static inline __kernel_fsid_t u64_to_fsid(u64 v)
{
	return (__kernel_fsid_t){.val = {(u32)v, (u32)(v >> 32)}};
}

static inline bool in_range32(u32 val, u32 start, u32 len)
{
	return (val - start) < len;
}

/* from upstream z_erofs_in_atomic(): can the bio endio path sleep? */
static inline bool bio_in_atomic(void)
{
	if (IS_ENABLED(CONFIG_PREEMPT) && rcu_preempt_depth())
		return true;
	if (!IS_ENABLED(CONFIG_PREEMPT_COUNT))
		return true;
	return !preemptible();
}

#ifndef lru_to_page
#define lru_to_page(head) (list_entry((head)->prev, struct page, lru))
#endif

#ifndef BIO_MAX_VECS
#define BIO_MAX_VECS	BIO_MAX_PAGES
#endif

#ifndef BLK_OPEN_READ
#define BLK_OPEN_READ	FMODE_READ
#endif

/*
 * 4.19 kvmalloc() passes __GFP_NOFAIL down to the high-order kmalloc
 * attempt (WARN in the page allocator) and vmalloc cannot honour it.
 * Retry a normal kvcalloc() instead, as later kernels do internally.
 */
static inline void *erofs_kvcalloc_nofail(size_t n, size_t size)
{
	void *p;

	while (!(p = kvcalloc(n, size, GFP_KERNEL)))
		schedule_timeout_uninterruptible(1);
	return p;
}

#endif
