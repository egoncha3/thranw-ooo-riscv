// SPDX-License-Identifier: GPL-2.0
/*
 * Test driver for the simulated SoC's copying device (rtl/rv64_soc.sv): it reads and
 * writes memory behind the caches, so Linux has to write back and drop cache lines
 * around each copy (Zicbom), or use uncached memory (Svpbmt).
 * linux/build.sh puts this file into the kernel tree (drivers/misc).
 */
#include <linux/dma-mapping.h>
#include <linux/io.h>
#include <linux/module.h>
#include <linux/of.h>
#include <linux/platform_device.h>
#include <linux/slab.h>

#define WORDS  64
#define ROUNDS 8

static void copy(void __iomem *regs, dma_addr_t from, dma_addr_t to)
{
	writeq(from, regs);
	writeq(to, regs + 8);
	writeq(WORDS, regs + 16);	/* starts it (after all earlier stores: writeq has a barrier) */
	readq(regs + 24);		/* answered when the copy is done */
}

static int differences(const u64 *p, u64 seed)
{
	int i, n = 0;

	for (i = 0; i < WORDS; i++)
		n += READ_ONCE(p[i]) != seed * (i + 1);
	return n;
}

static void fill(u64 *p, u64 seed)
{
	int i;

	for (i = 0; i < WORDS; i++)
		WRITE_ONCE(p[i], seed * (i + 1));
}

static int copytest_probe(struct platform_device *pdev)
{
	struct device *dev = &pdev->dev;
	size_t size = WORDS * sizeof(u64);
	void __iomem *regs = devm_platform_ioremap_resource(pdev, 0);
	u64 *src = devm_kmalloc(dev, size, GFP_KERNEL), *dst = devm_kmalloc(dev, size, GFP_KERNEL);
	dma_addr_t unc_dma, src_dma, dst_dma;
	u64 *unc, seed = 0x0123456789abcdefULL;
	int i, streaming = 0, uncached = 0, without = 0;

	if (IS_ERR(regs))
		return PTR_ERR(regs);
	unc = dmam_alloc_coherent(dev, size, &unc_dma, GFP_KERNEL);
	if (!src || !dst || !unc)
		return -ENOMEM;

	for (i = 0; i < ROUNDS; i++, seed += 0x1111) {
		/* cached buffers: the kernel cleans the source and drops the destination */
		fill(dst, 1);
		fill(src, seed);
		src_dma = dma_map_single(dev, src, size, DMA_TO_DEVICE);
		dst_dma = dma_map_single(dev, dst, size, DMA_FROM_DEVICE);
		copy(regs, src_dma, dst_dma);
		dma_unmap_single(dev, dst_dma, size, DMA_FROM_DEVICE);
		dma_unmap_single(dev, src_dma, size, DMA_TO_DEVICE);
		streaming += differences(dst, seed);

		/* an uncached buffer: written by the CPU, then by the device */
		fill(unc, ~seed);
		dst_dma = dma_map_single(dev, dst, size, DMA_FROM_DEVICE);
		copy(regs, unc_dma, dst_dma);
		dma_unmap_single(dev, dst_dma, size, DMA_FROM_DEVICE);
		uncached += differences(dst, ~seed);
		fill(src, seed ^ 5);
		src_dma = dma_map_single(dev, src, size, DMA_TO_DEVICE);
		copy(regs, src_dma, unc_dma);
		dma_unmap_single(dev, src_dma, size, DMA_TO_DEVICE);
		uncached += differences(unc, seed ^ 5);

		/* and to see that it matters: nothing done about the caches */
		fill(dst, 1);
		fill(src, ~seed);
		copy(regs, virt_to_phys(src), virt_to_phys(dst));
		without += differences(dst, ~seed);
	}
	dev_info(dev, "%d rounds of %d words. Wrong words: %d with cached buffers, %d with uncached ones (%d if the kernel ignores the caches)\n",
		 ROUNDS, WORDS, streaming, uncached, without);
	return 0;
}

static const struct of_device_id copytest_ids[] = {
	{ .compatible = "rv64-pipeline,sim-copy" },
	{ }
};

static struct platform_driver copytest_driver = {
	.probe = copytest_probe,
	.driver = { .name = "copytest", .of_match_table = copytest_ids },
};
builtin_platform_driver(copytest_driver);
