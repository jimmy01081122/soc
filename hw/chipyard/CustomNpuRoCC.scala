package chipyard

import chisel3._
import chisel3.util._
import org.chipsalliance.cde.config.{Config, Parameters}
import freechips.rocketchip.diplomacy._
import freechips.rocketchip.tile.{BuildRoCC, LazyRoCC, LazyRoCCModuleImp, OpcodeSet}
import freechips.rocketchip.amba.axi4._
import freechips.rocketchip.tilelink._

// Stage 4 (docs/plan.md §4.1): Chipyard LazyRoCC wrapper for our custom SV NPU
// (hw/npu/rtl/npu_top.sv). Connects:
//   - Rocket RoCC custom-3 (opcode 0x7b) <-> npu_top unified (funct7, rs1, rs2) command stream
//   - npu_top 128-bit AXI4 Master        <-> AXI4Fragmenter -> AXI4UserYanker -> AXI4ToTL -> tlNode
//   - PTW / L1 RoCC mem interfaces       <-> tied off (baremetal machine mode, no TLB in v0.1)

case class CustomNpuParams(
  dim:          Int = 8,
  elemW:        Int = 8,
  accW:         Int = 32,
  spadBanks:    Int = 4,
  spadBankRows: Int = 2048,
  accBanks:     Int = 2,
  accBankRows:  Int = 512,
  axiAddrBits:  Int = 32,
  axiDataBits:  Int = 128,
  axiIdBits:    Int = 4
)

class NpuTopBlackBox(params: CustomNpuParams) extends BlackBox(Map(
  "DIM"            -> params.dim,
  "ELEM_W"         -> params.elemW,
  "ACC_W"          -> params.accW,
  "SPAD_BANKS"     -> params.spadBanks,
  "SPAD_BANK_ROWS" -> params.spadBankRows,
  "ACC_BANKS"      -> params.accBanks,
  "ACC_BANK_ROWS"  -> params.accBankRows,
  "AXI_ADDR_W"     -> params.axiAddrBits,
  "AXI_DATA_W"     -> params.axiDataBits,
  "AXI_ID_W"       -> params.axiIdBits
)) with HasBlackBoxResource {

  override def desiredName: String = "npu_top"

  val io = IO(new Bundle {
    val clk       = Input(Clock())
    val rst_n     = Input(Bool())

    // Unified command channel
    val cmd_valid = Input(Bool())
    val cmd_ready = Output(Bool())
    val cmd_funct = Input(UInt(7.W))
    val cmd_rs1   = Input(UInt(64.W))
    val cmd_rs2   = Input(UInt(64.W))
    val cmd_rd    = Input(UInt(5.W))
    val cmd_xd    = Input(Bool())

    // Response channel
    val resp_valid = Output(Bool())
    val resp_ready = Input(Bool())
    val resp_rd    = Output(UInt(5.W))
    val resp_data  = Output(UInt(64.W))

    // Status & interrupt
    val busy      = Output(Bool())
    val interrupt = Output(Bool())

    // AXI4 Master Read Channels
    val m_axi_arid    = Output(UInt(params.axiIdBits.W))
    val m_axi_araddr  = Output(UInt(params.axiAddrBits.W))
    val m_axi_arlen   = Output(UInt(8.W))
    val m_axi_arsize  = Output(UInt(3.W))
    val m_axi_arburst = Output(UInt(2.W))
    val m_axi_arvalid = Output(Bool())
    val m_axi_arready = Input(Bool())

    val m_axi_rid     = Input(UInt(params.axiIdBits.W))
    val m_axi_rdata   = Input(UInt(params.axiDataBits.W))
    val m_axi_rresp   = Input(UInt(2.W))
    val m_axi_rlast   = Input(Bool())
    val m_axi_rvalid  = Input(Bool())
    val m_axi_rready  = Output(Bool())

    // AXI4 Master Write Channels
    val m_axi_awid    = Output(UInt(params.axiIdBits.W))
    val m_axi_awaddr  = Output(UInt(params.axiAddrBits.W))
    val m_axi_awlen   = Output(UInt(8.W))
    val m_axi_awsize  = Output(UInt(3.W))
    val m_axi_awburst = Output(UInt(2.W))
    val m_axi_awvalid = Output(Bool())
    val m_axi_awready = Input(Bool())

    val m_axi_wdata   = Output(UInt(params.axiDataBits.W))
    val m_axi_wstrb   = Output(UInt((params.axiDataBits / 8).W))
    val m_axi_wlast   = Output(Bool())
    val m_axi_wvalid  = Output(Bool())
    val m_axi_wready  = Input(Bool())

    val m_axi_bid     = Input(UInt(params.axiIdBits.W))
    val m_axi_bresp   = Input(UInt(2.W))
    val m_axi_bvalid  = Input(Bool())
    val m_axi_bready  = Output(Bool())
  })

  // Copied into generators/chipyard/src/main/resources/vsrc/npu/ by scripts/build_sim.sh
  addResource("/vsrc/npu/npu_pe_ws.sv")
  addResource("/vsrc/npu/npu_systolic_array.sv")
  addResource("/vsrc/npu/npu_requant.sv")
  addResource("/vsrc/npu/npu_dw_engine.sv")
  addResource("/vsrc/npu/npu_sram_sdp.sv")
  addResource("/vsrc/npu/npu_mem_subsys.sv")
  addResource("/vsrc/npu/npu_rob.sv")
  addResource("/vsrc/npu/npu_exec_ctrl.sv")
  addResource("/vsrc/npu/npu_dma_axi.sv")
  addResource("/vsrc/npu/npu_top.sv")
}

class CustomNpuRoCC(opcodes: OpcodeSet, val npuParams: CustomNpuParams = CustomNpuParams())(implicit p: Parameters)
    extends LazyRoCC(opcodes, nPTWPorts = 0) {

  override lazy val module = new CustomNpuRoCCModuleImp(this)

  val axiNode = AXI4MasterNode(Seq(AXI4MasterPortParameters(
    masters = Seq(AXI4MasterParameters(
      name      = "custom-npu-dma",
      id        = IdRange(0, 1 << npuParams.axiIdBits),
      maxFlight = Some(4)
    ))
  )))

  // AXI4 Master -> Fragmenter -> UserYanker -> AXI4ToTL -> RoCC tlNode (System Bus / L2)
  tlNode :=
    TLWidthWidget(npuParams.axiDataBits / 8) :=
    AXI4ToTL() :=
    AXI4UserYanker(capMaxFlight = Some(4)) :=
    AXI4Fragmenter() :=
    axiNode
}

class CustomNpuRoCCModuleImp(outer: CustomNpuRoCC) extends LazyRoCCModuleImp(outer) {
  val npu = Module(new NpuTopBlackBox(outer.npuParams))
  val (axi, _) = outer.axiNode.out(0)

  npu.io.clk   := clock
  npu.io.rst_n := !reset.asBool

  // RoCC command / response / status wiring
  npu.io.cmd_valid := io.cmd.valid
  io.cmd.ready     := npu.io.cmd_ready
  npu.io.cmd_funct := io.cmd.bits.inst.funct
  npu.io.cmd_rs1   := io.cmd.bits.rs1
  npu.io.cmd_rs2   := io.cmd.bits.rs2
  npu.io.cmd_rd    := io.cmd.bits.inst.rd
  npu.io.cmd_xd    := io.cmd.bits.inst.xd

  io.resp.valid     := npu.io.resp_valid
  npu.io.resp_ready := io.resp.ready
  io.resp.bits.rd   := npu.io.resp_rd
  io.resp.bits.data := npu.io.resp_data

  io.busy      := npu.io.busy
  io.interrupt := npu.io.interrupt

  // L1 RoCC mem port unused (DMA goes through AXI4ToTL -> tlNode -> L2)
  io.mem.req.valid := false.B
  io.mem.req.bits  := DontCare

  // AXI4 Read Channels
  axi.ar.valid      := npu.io.m_axi_arvalid
  npu.io.m_axi_arready := axi.ar.ready
  axi.ar.bits.id    := npu.io.m_axi_arid
  axi.ar.bits.addr  := npu.io.m_axi_araddr
  axi.ar.bits.len   := npu.io.m_axi_arlen
  axi.ar.bits.size  := npu.io.m_axi_arsize
  axi.ar.bits.burst := npu.io.m_axi_arburst
  axi.ar.bits.lock  := 0.U
  axi.ar.bits.cache := 0.U
  axi.ar.bits.prot  := 0.U
  axi.ar.bits.qos   := 0.U

  npu.io.m_axi_rvalid := axi.r.valid
  axi.r.ready         := npu.io.m_axi_rready
  npu.io.m_axi_rid    := axi.r.bits.id
  npu.io.m_axi_rdata  := axi.r.bits.data
  npu.io.m_axi_rresp  := axi.r.bits.resp
  npu.io.m_axi_rlast  := axi.r.bits.last

  // AXI4 Write Channels
  axi.aw.valid      := npu.io.m_axi_awvalid
  npu.io.m_axi_awready := axi.aw.ready
  axi.aw.bits.id    := npu.io.m_axi_awid
  axi.aw.bits.addr  := npu.io.m_axi_awaddr
  axi.aw.bits.len   := npu.io.m_axi_awlen
  axi.aw.bits.size  := npu.io.m_axi_awsize
  axi.aw.bits.burst := npu.io.m_axi_awburst
  axi.aw.bits.lock  := 0.U
  axi.aw.bits.cache := 0.U
  axi.aw.bits.prot  := 0.U
  axi.aw.bits.qos   := 0.U

  axi.w.valid     := npu.io.m_axi_wvalid
  npu.io.m_axi_wready := axi.w.ready
  axi.w.bits.data := npu.io.m_axi_wdata
  axi.w.bits.strb := npu.io.m_axi_wstrb
  axi.w.bits.last := npu.io.m_axi_wlast

  npu.io.m_axi_bvalid := axi.b.valid
  axi.b.ready         := npu.io.m_axi_bready
  npu.io.m_axi_bid    := axi.b.bits.id
  npu.io.m_axi_bresp  := axi.b.bits.resp
}

class WithCustomNpu(params: CustomNpuParams = CustomNpuParams()) extends Config((site, here, up) => {
  case BuildRoCC => up(BuildRoCC) ++ Seq((p: Parameters) => {
    implicit val q = p
    LazyModule(new CustomNpuRoCC(OpcodeSet.custom3, params))
  })
})

// Same Rocket SoC as Gemmini8x8RocketConfig (1 huge Rocket core, 128-bit system bus)
// for apple-to-apple Stage 4 benchmarking against Gemmini 8x8.
class CustomNpu8x8RocketConfig extends Config(
  new WithCustomNpu(CustomNpuParams(dim = 8, spadBankRows = 2048, accBankRows = 512)) ++
  new freechips.rocketchip.rocket.WithNHugeCores(1) ++
  new chipyard.config.WithSystemBusWidth(128) ++
  new chipyard.config.AbstractConfig
)

// 16x16 simulation comparison config matching GemminiRocketConfig capacity (256 KB / 64 KB).
class CustomNpu16x16RocketConfig extends Config(
  new WithCustomNpu(CustomNpuParams(dim = 16, spadBankRows = 4096, accBankRows = 512)) ++
  new freechips.rocketchip.rocket.WithNHugeCores(1) ++
  new chipyard.config.WithSystemBusWidth(128) ++
  new chipyard.config.AbstractConfig
)
