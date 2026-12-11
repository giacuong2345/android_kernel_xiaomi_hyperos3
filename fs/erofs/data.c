// SPDX-License-Identifier: GPL-2.0-only
/*
 * Copyright (C) 2017-2018 HUAWEI, Inc.
 *             https://www.huawei.com/
 * Copyright (C) 2021, Alibaba Cloud
 */
#include "internal.h"
#include <linux/prefetch.h>
#include <linux/sched/mm.h>
#include <linux/uio.h>
#include <trace/events/erofs.h>

void erofs_unmap_metabuf(struct erofs_buf *buf)
{
	if (buf->kmap_type == EROFS_KMAP)
		kunmap_local(buf->base);
	buf->base = NULL;
	buf->kmap_type = EROFS_NO_KMAP;
}

void erofs_put_metabuf(struct erofs_buf *buf)
{
	if (!buf->page)
		return;
	erofs_unmap_metabuf(buf);
	put_page(buf->page);
	buf->page = NULL;
}

/*
 * Derive the block size from inode->i_blkbits to make compatible with
 * anonymous inode in fscache mode.
 */
void *erofs_bread(struct erofs_buf *buf, erofs_blk_t blkaddr,
		  enum erofs_kmap_type type)
{
	struct inode *inode = buf->inode;
	erofs_off_t offset = (erofs_off_t)blkaddr << inode->i_blkbits;
	pgoff_t index = offset >> PAGE_SHIFT;
	struct page *page = buf->page;
	unsigned int nofs_flag;

	if (!page || page->index != index) {
		erofs_put_metabuf(buf);

		nofs_flag = memalloc_nofs_save();
		page = read_cache_page(inode->i_mapping, index, NULL, NULL);
		memalloc_nofs_restore(nofs_flag);
		if (IS_ERR(page))
			return page;

		/* should already be PageUptodate, no need to lock page */
		buf->page = page;
	}
	if (buf->kmap_type == EROFS_NO_KMAP) {
		if (type == EROFS_KMAP)
			buf->base = kmap_local_page(page);
		buf->kmap_type = type;
	} else if (buf->kmap_type != type) {
		DBG_BUGON(1);
		return ERR_PTR(-EFAULT);
	}
	if (type == EROFS_NO_KMAP)
		return NULL;
	return buf->base + (offset & ~PAGE_MASK);
}

void erofs_init_metabuf(struct erofs_buf *buf, struct super_block *sb)
{
	if (erofs_is_fscache_mode(sb))
		buf->inode = EROFS_SB(sb)->s_fscache->inode;
	else
		buf->inode = sb->s_bdev->bd_inode;
}

void *erofs_read_metabuf(struct erofs_buf *buf, struct super_block *sb,
			 erofs_blk_t blkaddr, enum erofs_kmap_type type)
{
	erofs_init_metabuf(buf, sb);
	return erofs_bread(buf, blkaddr, type);
}

static int erofs_map_blocks_flatmode(struct inode *inode,
				     struct erofs_map_blocks *map)
{
	erofs_blk_t nblocks, lastblk;
	u64 offset = map->m_la;
	struct erofs_inode *vi = EROFS_I(inode);
	struct super_block *sb = inode->i_sb;
	bool tailendpacking = (vi->datalayout == EROFS_INODE_FLAT_INLINE);

	nblocks = erofs_iblks(inode);
	lastblk = nblocks - tailendpacking;

	/* there is no hole in flatmode */
	map->m_flags = EROFS_MAP_MAPPED;
	if (offset < erofs_pos(sb, lastblk)) {
		map->m_pa = erofs_pos(sb, vi->raw_blkaddr) + map->m_la;
		map->m_plen = erofs_pos(sb, lastblk) - offset;
	} else if (tailendpacking) {
		map->m_pa = erofs_iloc(inode) + vi->inode_isize +
			vi->xattr_isize + erofs_blkoff(sb, offset);
		map->m_plen = inode->i_size - offset;

		/* inline data should be located in the same meta block */
		if (erofs_blkoff(sb, map->m_pa) + map->m_plen > sb->s_blocksize) {
			erofs_err(sb, "inline data cross block boundary @ nid %llu",
				  vi->nid);
			DBG_BUGON(1);
			return -EFSCORRUPTED;
		}
		map->m_flags |= EROFS_MAP_META;
	} else {
		erofs_err(sb, "internal error @ nid: %llu (size %llu), m_la 0x%llx",
			  vi->nid, inode->i_size, map->m_la);
		DBG_BUGON(1);
		return -EIO;
	}
	return 0;
}

int erofs_map_blocks(struct inode *inode, struct erofs_map_blocks *map)
{
	struct super_block *sb = inode->i_sb;
	struct erofs_inode *vi = EROFS_I(inode);
	struct erofs_inode_chunk_index *idx;
	struct erofs_buf buf = __EROFS_BUF_INITIALIZER;
	u64 chunknr;
	unsigned int unit;
	erofs_off_t pos;
	void *kaddr;
	int err = 0;

	trace_erofs_map_blocks_enter(inode, map, 0);
	map->m_deviceid = 0;
	if (map->m_la >= inode->i_size) {
		/* leave out-of-bound access unmapped */
		map->m_flags = 0;
		map->m_plen = 0;
		goto out;
	}

	if (vi->datalayout != EROFS_INODE_CHUNK_BASED) {
		err = erofs_map_blocks_flatmode(inode, map);
		goto out;
	}

	if (vi->chunkformat & EROFS_CHUNK_FORMAT_INDEXES)
		unit = sizeof(*idx);			/* chunk index */
	else
		unit = EROFS_BLOCK_MAP_ENTRY_SIZE;	/* block map */

	chunknr = map->m_la >> vi->chunkbits;
	pos = ALIGN(erofs_iloc(inode) + vi->inode_isize +
		    vi->xattr_isize, unit) + unit * chunknr;

	kaddr = erofs_read_metabuf(&buf, sb, erofs_blknr(sb, pos), EROFS_KMAP);
	if (IS_ERR(kaddr)) {
		err = PTR_ERR(kaddr);
		goto out;
	}
	map->m_la = chunknr << vi->chunkbits;
	map->m_plen = min_t(erofs_off_t, 1UL << vi->chunkbits,
			round_up(inode->i_size - map->m_la, sb->s_blocksize));

	/* handle block map */
	if (!(vi->chunkformat & EROFS_CHUNK_FORMAT_INDEXES)) {
		__le32 *blkaddr = kaddr + erofs_blkoff(sb, pos);

		if (le32_to_cpu(*blkaddr) == EROFS_NULL_ADDR) {
			map->m_flags = 0;
		} else {
			map->m_pa = erofs_pos(sb, le32_to_cpu(*blkaddr));
			map->m_flags = EROFS_MAP_MAPPED;
		}
		goto out_unlock;
	}
	/* parse chunk indexes */
	idx = kaddr + erofs_blkoff(sb, pos);
	switch (le32_to_cpu(idx->blkaddr)) {
	case EROFS_NULL_ADDR:
		map->m_flags = 0;
		break;
	default:
		map->m_deviceid = le16_to_cpu(idx->device_id) &
			EROFS_SB(sb)->device_id_mask;
		map->m_pa = erofs_pos(sb, le32_to_cpu(idx->blkaddr));
		map->m_flags = EROFS_MAP_MAPPED;
		break;
	}
out_unlock:
	erofs_put_metabuf(&buf);
out:
	if (!err)
		map->m_llen = map->m_plen;
	trace_erofs_map_blocks_exit(inode, map, 0, err);
	return err;
}

int erofs_map_dev(struct super_block *sb, struct erofs_map_dev *map)
{
	struct erofs_dev_context *devs = EROFS_SB(sb)->devs;
	struct erofs_device_info *dif;
	int id;

	map->m_bdev = sb->s_bdev;
	map->m_daxdev = EROFS_SB(sb)->dax_dev;
	map->m_dax_part_off = EROFS_SB(sb)->dax_part_off;
	map->m_fscache = EROFS_SB(sb)->s_fscache;

	if (map->m_deviceid) {
		down_read(&devs->rwsem);
		dif = idr_find(&devs->tree, map->m_deviceid - 1);
		if (!dif) {
			up_read(&devs->rwsem);
			return -ENODEV;
		}
		if (devs->flatdev) {
			map->m_pa += erofs_pos(sb, dif->mapped_blkaddr);
			up_read(&devs->rwsem);
			return 0;
		}
		map->m_bdev = dif->bdev_handle ? dif->bdev_handle->bdev : NULL;
		map->m_daxdev = dif->dax_dev;
		map->m_dax_part_off = dif->dax_part_off;
		map->m_fscache = dif->fscache;
		up_read(&devs->rwsem);
	} else if (devs->extra_devices && !devs->flatdev) {
		down_read(&devs->rwsem);
		idr_for_each_entry(&devs->tree, dif, id) {
			erofs_off_t startoff, length;

			if (!dif->mapped_blkaddr)
				continue;
			startoff = erofs_pos(sb, dif->mapped_blkaddr);
			length = erofs_pos(sb, dif->blocks);

			if (map->m_pa >= startoff &&
			    map->m_pa < startoff + length) {
				map->m_pa -= startoff;
				map->m_bdev = dif->bdev_handle ?
					      dif->bdev_handle->bdev : NULL;
				map->m_daxdev = dif->dax_dev;
				map->m_dax_part_off = dif->dax_part_off;
				map->m_fscache = dif->fscache;
				break;
			}
		}
		up_read(&devs->rwsem);
	}
	return 0;
}

static int erofs_iomap_begin(struct inode *inode, loff_t offset, loff_t length,
		unsigned int flags, struct iomap *iomap)
{
	int ret;
	struct super_block *sb = inode->i_sb;
	struct erofs_map_blocks map;
	struct erofs_map_dev mdev;

	map.m_la = offset;
	map.m_llen = length;

	ret = erofs_map_blocks(inode, &map);
	if (ret < 0)
		return ret;

	mdev = (struct erofs_map_dev) {
		.m_deviceid = map.m_deviceid,
		.m_pa = map.m_pa,
	};
	ret = erofs_map_dev(sb, &mdev);
	if (ret)
		return ret;

	iomap->offset = map.m_la;
	iomap->bdev = mdev.m_bdev;
	iomap->length = map.m_llen;
	iomap->flags = 0;
	iomap->private = NULL;

	if (!(map.m_flags & EROFS_MAP_MAPPED)) {
		iomap->type = IOMAP_HOLE;
		iomap->addr = IOMAP_NULL_ADDR;
		if (!iomap->length)
			iomap->length = length;
		return 0;
	}

	if (map.m_flags & EROFS_MAP_META) {
		void *ptr;
		struct erofs_buf buf = __EROFS_BUF_INITIALIZER;

		iomap->type = IOMAP_INLINE;
		ptr = erofs_read_metabuf(&buf, sb,
				erofs_blknr(sb, mdev.m_pa), EROFS_KMAP);
		if (IS_ERR(ptr))
			return PTR_ERR(ptr);
		iomap->inline_data = ptr + erofs_blkoff(sb, mdev.m_pa);
		iomap->private = buf.base;
	} else {
		iomap->type = IOMAP_MAPPED;
		iomap->addr = mdev.m_pa;
	}
	return 0;
}

static int erofs_iomap_end(struct inode *inode, loff_t pos, loff_t length,
		ssize_t written, unsigned int flags, struct iomap *iomap)
{
	void *ptr = iomap->private;

	if (ptr) {
		struct erofs_buf buf = {
			.page = kmap_to_page(ptr),
			.base = ptr,
			.kmap_type = EROFS_KMAP,
		};

		DBG_BUGON(iomap->type != IOMAP_INLINE);
		erofs_put_metabuf(&buf);
	} else {
		DBG_BUGON(iomap->type == IOMAP_INLINE);
	}
	return written;
}

static const struct iomap_ops erofs_iomap_ops = {
	.iomap_begin = erofs_iomap_begin,
	.iomap_end = erofs_iomap_end,
};

int erofs_fiemap(struct inode *inode, struct fiemap_extent_info *fieinfo,
		 u64 start, u64 len)
{
	if (erofs_inode_is_data_compressed(EROFS_I(inode)->datalayout)) {
#ifdef CONFIG_EROFS_FS_ZIP
		return iomap_fiemap(inode, fieinfo, start, len,
				    &z_erofs_iomap_report_ops);
#else
		return -EOPNOTSUPP;
#endif
	}
	return iomap_fiemap(inode, fieinfo, start, len, &erofs_iomap_ops);
}

static void erofs_raw_read_endio(struct bio *bio)
{
	const blk_status_t err = bio->bi_status;
	struct bio_vec *bvec;
	int i;

	bio_for_each_segment_all(bvec, bio, i) {
		struct page *page = bvec->bv_page;

		/* page is already locked */
		DBG_BUGON(PageUptodate(page));
		if (err)
			SetPageError(page);
		else
			SetPageUptodate(page);
		unlock_page(page);
	}
	bio_put(bio);
}

struct erofs_raw_read_ctx {
	struct bio *bio;
	struct block_device *bdev;
	erofs_off_t next_pa;	/* device position following the bio */
};

static void erofs_raw_submit(struct erofs_raw_read_ctx *ctx)
{
	if (ctx->bio) {
		submit_bio(ctx->bio);
		ctx->bio = NULL;
	}
}

/*
 * Slow but simple path for block sizes below PAGE_SIZE (not used by
 * Android images): fill the page block by block, copying each mapped
 * block through the block device page cache.
 */
static int erofs_raw_read_page_small(struct page *page)
{
	struct inode *const inode = page->mapping->host;
	struct super_block *const sb = inode->i_sb;
	struct erofs_buf buf = __EROFS_BUF_INITIALIZER;
	erofs_off_t pos = (erofs_off_t)page->index << PAGE_SHIFT;
	unsigned int done = 0;
	void *dst = kmap(page);
	int err = 0;

	while (done < PAGE_SIZE) {
		struct erofs_map_blocks map = { .m_la = pos + done };
		struct erofs_map_dev mdev;
		erofs_off_t skip, len;
		unsigned int bdbits;
		void *src;

		err = erofs_map_blocks(inode, &map);
		if (err)
			break;
		if (!(map.m_flags & EROFS_MAP_MAPPED)) {
			/* hole or beyond EOF: zero up to the next block */
			len = sb->s_blocksize - erofs_blkoff(sb, pos + done);
			if (map.m_plen && map.m_la + map.m_plen > pos + done)
				len = map.m_la + map.m_plen - (pos + done);
			len = min_t(erofs_off_t, len, PAGE_SIZE - done);
			memset(dst + done, 0, len);
			done += len;
			continue;
		}
		skip = pos + done - map.m_la;
		if (skip >= map.m_plen) {
			DBG_BUGON(1);
			err = -EFSCORRUPTED;
			break;
		}
		mdev = (struct erofs_map_dev) {
			.m_deviceid = map.m_deviceid,
			.m_pa = map.m_pa + skip,
		};
		err = erofs_map_dev(sb, &mdev);
		if (err)
			break;
		/* copy at most up to the end of this device block */
		len = min_t(erofs_off_t, map.m_plen - skip,
			    sb->s_blocksize - erofs_blkoff(sb, mdev.m_pa));
		len = min_t(erofs_off_t, len, PAGE_SIZE - done);

		/*
		 * Address the device page cache in units of its own i_blkbits,
		 * which need not match the EROFS block size; an aligned EROFS
		 * block never crosses a page.
		 */
		if (!mdev.m_bdev) {
			err = -EIO;
			break;
		}
		buf.inode = mdev.m_bdev->bd_inode;
		bdbits = buf.inode->i_blkbits;
		src = erofs_bread(&buf, mdev.m_pa >> bdbits, EROFS_KMAP);
		if (IS_ERR(src)) {
			err = PTR_ERR(src);
			break;
		}
		memcpy(dst + done, src + (mdev.m_pa & ((1ULL << bdbits) - 1)), len);
		done += len;
	}
	erofs_put_metabuf(&buf);
	kunmap(page);
	if (err) {
		SetPageError(page);
		ClearPageUptodate(page);
	} else {
		flush_dcache_page(page);
		SetPageUptodate(page);
	}
	unlock_page(page);
	return err;
}

/*
 * Read one page of an uncompressed file. With block size == PAGE_SIZE a
 * page maps to a single extent: a hole, inline (tail-packed) metadata or
 * a contiguous device range that can be merged into the pending bio.
 */
static int erofs_raw_read_page(struct erofs_raw_read_ctx *ctx,
			       struct page *page, unsigned int nr_pages)
{
	struct inode *const inode = page->mapping->host;
	struct super_block *const sb = inode->i_sb;
	struct erofs_map_blocks map = {
		.m_la = (erofs_off_t)page->index << PAGE_SHIFT,
	};
	struct erofs_map_dev mdev;
	erofs_off_t pos = map.m_la, pa, plen;
	int err;

	if (PageUptodate(page)) {
		unlock_page(page);
		return 0;
	}

	if (sb->s_blocksize_bits < PAGE_SHIFT) {
		erofs_raw_submit(ctx);
		return erofs_raw_read_page_small(page);
	}

	err = erofs_map_blocks(inode, &map);
	if (err)
		goto err_out;

	if (!(map.m_flags & EROFS_MAP_MAPPED)) {
		zero_user_segment(page, 0, PAGE_SIZE);
		SetPageUptodate(page);
		unlock_page(page);
		return 0;
	}

	/*
	 * erofs_map_blocks() may return an extent starting before this page
	 * (e.g. the whole chunk of a chunk-based inode): skip to our page.
	 */
	if (pos < map.m_la || pos - map.m_la >= map.m_plen) {
		DBG_BUGON(1);
		err = -EFSCORRUPTED;
		goto err_out;
	}
	mdev = (struct erofs_map_dev) {
		.m_deviceid = map.m_deviceid,
		.m_pa = map.m_pa,
	};
	err = erofs_map_dev(sb, &mdev);
	if (err)
		goto err_out;
	pa = mdev.m_pa + (pos - map.m_la);
	plen = map.m_plen - (pos - map.m_la);

	if (map.m_flags & EROFS_MAP_META) {
		struct erofs_buf buf = __EROFS_BUF_INITIALIZER;
		unsigned int len = min_t(erofs_off_t, plen, PAGE_SIZE);
		void *src, *dst;

		src = erofs_read_metabuf(&buf, sb, erofs_blknr(sb, pa),
					 EROFS_KMAP);
		if (IS_ERR(src)) {
			err = PTR_ERR(src);
			goto err_out;
		}
		dst = kmap_atomic(page);
		memcpy(dst, src + erofs_blkoff(sb, pa), len);
		memset(dst + len, 0, PAGE_SIZE - len);
		kunmap_atomic(dst);
		erofs_put_metabuf(&buf);
		flush_dcache_page(page);
		SetPageUptodate(page);
		unlock_page(page);
		return 0;
	}

	/* pa must be block-aligned for raw reading */
	if (erofs_blkoff(sb, pa) || !mdev.m_bdev) {
		DBG_BUGON(1);
		err = -EFSCORRUPTED;
		goto err_out;
	}

	if (ctx->bio && (ctx->bdev != mdev.m_bdev ||
			 ctx->next_pa != pa))
		erofs_raw_submit(ctx);
retry:
	if (!ctx->bio) {
		unsigned int nr = min_t(unsigned int, nr_pages,
				DIV_ROUND_UP(plen, PAGE_SIZE));

		ctx->bio = bio_alloc(GFP_NOIO,
				     clamp_t(unsigned int, nr, 1, BIO_MAX_PAGES));
		bio_set_dev(ctx->bio, mdev.m_bdev);
		ctx->bio->bi_iter.bi_sector = pa >> 9;
		ctx->bio->bi_opf = REQ_OP_READ;
		ctx->bio->bi_end_io = erofs_raw_read_endio;
		ctx->bdev = mdev.m_bdev;
	}
	if (bio_add_page(ctx->bio, page, PAGE_SIZE, 0) < PAGE_SIZE) {
		erofs_raw_submit(ctx);
		goto retry;
	}
	ctx->next_pa = pa + PAGE_SIZE;
	return 0;

err_out:
	SetPageError(page);
	ClearPageUptodate(page);
	unlock_page(page);
	return err;
}

/*
 * since we dont have write or truncate flows, so no inode
 * locking needs to be held at the moment.
 */
static int erofs_readpage(struct file *file, struct page *page)
{
	struct erofs_raw_read_ctx ctx = {};
	int err;

	trace_erofs_readpage(page, true);
	err = erofs_raw_read_page(&ctx, page, 1);
	erofs_raw_submit(&ctx);
	return err;
}

static int erofs_readpages(struct file *filp, struct address_space *mapping,
			   struct list_head *pages, unsigned int nr_pages)
{
	struct erofs_raw_read_ctx ctx = {};
	gfp_t gfp = readahead_gfp_mask(mapping);
	struct page *page = list_last_entry(pages, struct page, lru);

	trace_erofs_readpages(mapping->host, page->index, nr_pages, true);

	for (; nr_pages; --nr_pages) {
		page = list_entry(pages->prev, struct page, lru);

		prefetchw(&page->flags);
		list_del(&page->lru);
		if (!add_to_page_cache_lru(page, mapping, page->index, gfp)) {
			int err = erofs_raw_read_page(&ctx, page, nr_pages);

			/* all the page errors are ignored when readahead */
			if (err)
				erofs_err(mapping->host->i_sb,
					  "readahead error at page %lu @ nid %llu",
					  page->index, EROFS_I(mapping->host)->nid);
		}
		put_page(page);
	}
	DBG_BUGON(!list_empty(pages));
	erofs_raw_submit(&ctx);
	return 0;
}

static sector_t erofs_bmap(struct address_space *mapping, sector_t block)
{
	return iomap_bmap(mapping, block, &erofs_iomap_ops);
}

static ssize_t erofs_file_read_iter(struct kiocb *iocb, struct iov_iter *to)
{
	/* no need taking (shared) inode lock since it's a ro filesystem */
	if (!iov_iter_count(to))
		return 0;

	if (iocb->ki_flags & IOCB_DIRECT) {
		struct inode *inode = file_inode(iocb->ki_filp);
		struct block_device *bdev = inode->i_sb->s_bdev;
		unsigned int blksize_mask;

		/*
		 * The 4.19 iomap direct I/O code only handles inline data at
		 * file offset 0 (and BUG()s otherwise), so tail-packed inodes
		 * are served through the page cache instead.
		 */
		if (EROFS_I(inode)->datalayout == EROFS_INODE_FLAT_INLINE) {
			iocb->ki_flags &= ~IOCB_DIRECT;
			return generic_file_read_iter(iocb, to);
		}

		/* nothing to read at or past EOF, whatever the alignment */
		if (iocb->ki_pos >= i_size_read(inode))
			return 0;

		if (bdev)
			blksize_mask = bdev_logical_block_size(bdev) - 1;
		else
			blksize_mask = i_blocksize(inode) - 1;

		if ((iocb->ki_pos | iov_iter_count(to) |
		     iov_iter_alignment(to)) & blksize_mask)
			return -EINVAL;

		return iomap_dio_rw(iocb, to, &erofs_iomap_ops, NULL);
	}
	return generic_file_read_iter(iocb, to);
}

/* for uncompressed (aligned) files and raw access for other files */
const struct address_space_operations erofs_raw_access_aops = {
	.readpage = erofs_readpage,
	.readpages = erofs_readpages,
	.bmap = erofs_bmap,
	.direct_IO = noop_direct_IO,
};

#define erofs_file_mmap	generic_file_readonly_mmap

const struct file_operations erofs_file_fops = {
	.llseek		= generic_file_llseek,
	.read_iter	= erofs_file_read_iter,
	.mmap		= erofs_file_mmap,
	.get_unmapped_area = thp_get_unmapped_area,
	.splice_read	= generic_file_splice_read,
};
