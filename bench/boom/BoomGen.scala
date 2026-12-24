// BoomGen.scala - BOOM v3 (SonicBOOM) with SiFive's inclusive L2 behind plain AXI4 ports, for bench/boom
//
// Chipyard's MediumBoomV3Config, LargeBoomV3Config and MegaBoomV3Config without its test harness, UART,
// serial link and debug module: memory (0x8000_0000) and I/O (0xF000_0000) are 64-bit AXI4 ports,
// as in rv64_soc.
package boomcmp

import chisel3._
import org.chipsalliance.cde.config._
import org.chipsalliance.diplomacy.lazymodule._
import freechips.rocketchip.devices.debug.DebugModuleKey
import freechips.rocketchip.devices.tilelink.BootROMLocated
import freechips.rocketchip.subsystem._
import freechips.rocketchip.system._

class Common(l2KB: Int) extends Config(
  new Config((site, here, up) => {
    case DebugModuleKey => None
    case BootROMLocated(InSubsystem) => None
    case HasTilesExternalResetVectorKey => true
    case ExtMem => Some(MemoryPortParams(MasterPortParams(BigInt(0x80000000L), BigInt(0x10000000L), 8, 4), 1))
    case ExtBus => Some(MasterPortParams(BigInt(0xF0000000L), BigInt(0x01000000L), 8, 4))
  }) ++
  new WithoutTLMonitors ++ new WithNoSlavePort ++
  new WithInclusiveCache(capacityKB = l2KB) ++         // Chipyard's defaults otherwise: 8 ways, 1 bank
  new WithCoherentBusTopology ++ new BaseConfig)

class WideBus extends Config((site, here, up) => {     // chipyard.config.WithSystemBusWidth(128)
  case SystemBusKey => up(SystemBusKey, site).copy(beatBytes = 16)
})

// Short forward branches become predicated instructions. Off in Chipyard's configurations; the 6.2 CoreMark/MHz that
// BOOM's authors publish are with it (their mailing list, "SonicBOOM (BOOMv3) Released")
class WithSFB extends Config((site, here, up) => {
  case TilesLocated(InSubsystem) => up(TilesLocated(InSubsystem), site) map {
    case t: boom.v3.common.BoomTileAttachParams =>
      t.copy(tileParams = t.tileParams.copy(core = t.tileParams.core.copy(enableSFBOpt = true)))
    case other => other
  }
})

class BoomSystem(implicit p: Parameters) extends RocketSubsystem
    with HasAsyncExtInterrupts with CanHaveMasterAXI4MemPort with CanHaveMasterAXI4MMIOPort {
  override lazy val module = new BoomSystemImp(this)
}
class BoomSystemImp(o: BoomSystem) extends RocketSubsystemModuleImp(o) with HasRTCModuleImp with HasExtInterruptsModuleImp

class BoomTop()(implicit p: Parameters) extends Module {
  override def desiredName = "BoomTop"
  val l = LazyModule(new BoomSystem)
  val dut = Module(l.module)
  l.io_clocks.get.elements.values.foreach { c => c.clock := clock; c.reset := reset }
  l.module.interrupts := 0.U
  val mem  = IO(chiselTypeOf(l.mem_axi4.head));  mem  <> l.mem_axi4.head
  val mmio = IO(chiselTypeOf(l.mmio_axi4.head)); mmio <> l.mmio_axi4.head
  l.module.reset_vector.foreach(_ := BigInt(0x80000000L).U)
}

object BoomGen extends App {                           // medium|large|mega[-sfb]  L2_KiB  output.fir
  val Array(size, l2, out) = args
  val common = new Common(l2.toInt)
  val base = size.stripSuffix("-sfb") match {
    case "medium" => new Config(new boom.v3.common.WithNMediumBooms(1) ++ common)
    case "large"  => new Config(new boom.v3.common.WithNLargeBooms(1) ++ new WideBus ++ common)
    case "mega"   => new Config(new boom.v3.common.WithNMegaBooms(1) ++ new WideBus ++ common)
  }
  implicit val p: Parameters = if (size.endsWith("-sfb")) new Config(new WithSFB ++ base) else base
  circt.stage.ChiselStage.emitCHIRRTLFile(new BoomTop, Array("--target-dir", out))
}
