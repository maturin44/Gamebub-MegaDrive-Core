package megadrive

import chisel3._
import chisel3.util._
import lib.mem.{MemoryInterface, MemoryMap, RegisterMap}
import net.gamebub.framework.Core
import net.gamebub.framework.interface._

object HandheldMegaDrive {
  object CommandState extends ChiselEnum {
    val idle, busy, error, done = Value
  }

  /**
   * MMCM VCO = 50 MHz / 4 * 60.125 = 751.5625 MHz.
   *   clk_sys       = VCO / 14 = 53.683036 MHz (-0.019% vs NTSC 53.693175 MHz)
   *   clk_md / ram  = VCO / 7  = 107.366071 MHz (exact 2x synchronous)
   *   clk_sdram_out = VCO / 7  @ 180.0 deg (with ODDR+OBUF delay, centers Game Bub Rev 4 SDR SDRAM setup/hold and CL=2 reads)
   *   clk_spi       = VCO / 5  = 150.312500 MHz (15x 10 MHz read, 7.5x 20 MHz write)
   *   clk_display   = VCO / 26 = 28.906250 MHz (within ILI9806E 25.8..35.0 MHz range)
   */
  val mmcmDivide = 4
  val mmcmMultiply = 60.125
  val mmcmVcoHz = 50_000_000.0 / mmcmDivide * mmcmMultiply

  val systemDivider = 14
  val mdDivider = 7
  val sdramOutPhase = 180.0
  val spiDivider = 5

  /** NTSC Mega Drive frame: 3420 MCLK cycles/line * 262 lines = 896,040 MCLK cycles. */
  val clocksPerFrame = 3420 * 262

  /** File IDs matching metadata/files.json */
  val FileRom = 0
  val FileSave = 1

  /** 64 KiB cartridge SRAM / battery save window */
  val SaveSizeBytes = 65536

  /** Interface of the Verilog top-level wrapper module `megadrive_gamebub`. */
  class MegaDriveIO extends Bundle {
    val clockMd = Input(Clock())
    val clockSdramOut = Input(Clock())

    val coreReset = Input(Bool())
    val softReset = Input(Bool())
    val corePause = Input(Bool())

    /** Settings register (0x00002004):
     *  [1:0] region (0=Auto, 1=USA, 2=Japan, 3=Europe)
     *  [2]   six_btn_mode (1=6-button, 0=3-button)
     *  [3]   btn_layout (0=Y/B/A->A/B/C, 1=B/A/R->A/B/C)
     *  [4]   fm_mode (0=YM2612, 1=YM3438)
     *  [5]   audio_filter (1=on, 0=off)
     */
    val cfgRegion = Input(UInt(2.W))
    val cfgSixBtn = Input(Bool())
    val cfgFmMode = Input(Bool())
    val cfgAudioFilter = Input(Bool())

    /** Host ROM port (0x3000_0000, 32-bit words, little-endian byte order from SPI) */
    val romLoading = Input(Bool())
    val romEnable = Input(Bool())
    val romWrite = Input(Bool())
    val romAddress = Input(UInt(24.W))
    val romDataWrite = Input(UInt(32.W))
    val romDataRead = Output(UInt(32.W))
    val romDone = Output(Bool())
    val sdramReady = Output(Bool())

    /** Host Save RAM port (0x4000_0000, 64 KiB, 32-bit words) */
    val saveEnable = Input(Bool())
    val saveWrite = Input(Bool())
    val saveAddress = Input(UInt(16.W))
    val saveDataWrite = Input(UInt(32.W))
    val saveDataRead = Output(UInt(32.W))
    val saveDone = Output(Bool())

    /** Player 1 & Player 2 buttons: {z, y, x, mode, start, c, b, a, up, down, left, right} */
    val p1Buttons = Input(UInt(12.W))
    val p2Buttons = Input(UInt(12.W))

    /** VideoV0 outputs in clk_sys domain */
    val videoR = Output(UInt(4.W))
    val videoG = Output(UInt(4.W))
    val videoB = Output(UInt(4.W))
    val videoDataEnable = Output(Bool())
    val videoHblank = Output(Bool())
    val videoVblank = Output(Bool())

    /** Signed 16-bit stereo audio in clk_sys domain */
    val audioLeft = Output(SInt(16.W))
    val audioRight = Output(SInt(16.W))

    /** SDRAM physical pins (Chip 0, 16-bit) */
    val sdramClock = Output(Bool())
    val sdramCke = Output(Bool())
    val sdramCs = Output(Bool())
    val sdramRas = Output(Bool())
    val sdramCas = Output(Bool())
    val sdramWe = Output(Bool())
    val sdramDqm = Output(UInt(2.W))
    val sdramBank = Output(UInt(2.W))
    val sdramAddress = Output(UInt(13.W))
    val sdramDataIn = Input(UInt(16.W))
    val sdramDataOut = Output(UInt(16.W))
    val sdramDataDir = Output(Bool())
  }

  class megadrive_gamebub extends ExtModule {
    val io = FlatIO(new Bundle {
      val clock = Input(Clock())
      val reset = Input(Bool())
      val clockMd = Input(Clock())
      val clockSdramOut = Input(Clock())

      val coreReset = Input(Bool())
      val softReset = Input(Bool())
      val corePause = Input(Bool())

      val cfgRegion = Input(UInt(2.W))
      val cfgSixBtn = Input(Bool())
      val cfgFmMode = Input(Bool())
      val cfgAudioFilter = Input(Bool())

      val romLoading = Input(Bool())
      val romEnable = Input(Bool())
      val romWrite = Input(Bool())
      val romAddress = Input(UInt(24.W))
      val romDataWrite = Input(UInt(32.W))
      val romDataRead = Output(UInt(32.W))
      val romDone = Output(Bool())
      val sdramReady = Output(Bool())

      val saveEnable = Input(Bool())
      val saveWrite = Input(Bool())
      val saveAddress = Input(UInt(16.W))
      val saveDataWrite = Input(UInt(32.W))
      val saveDataRead = Output(UInt(32.W))
      val saveDone = Output(Bool())

      val raEnable = Input(Bool())
      val raWrite = Input(Bool())
      val raAddress = Input(UInt(20.W))
      val raDataRead = Output(UInt(32.W))
      val raDone = Output(Bool())

      val p1Buttons = Input(UInt(12.W))
      val p2Buttons = Input(UInt(12.W))

      val videoR = Output(UInt(4.W))
      val videoG = Output(UInt(4.W))
      val videoB = Output(UInt(4.W))
      val videoDataEnable = Output(Bool())
      val videoHblank = Output(Bool())
      val videoVblank = Output(Bool())

      val audioLeft = Output(SInt(16.W))
      val audioRight = Output(SInt(16.W))

      val sdramClock = Output(Bool())
      val sdramCke = Output(Bool())
      val sdramCs = Output(Bool())
      val sdramRas = Output(Bool())
      val sdramCas = Output(Bool())
      val sdramWe = Output(Bool())
      val sdramDqm = Output(UInt(2.W))
      val sdramBank = Output(UInt(2.W))
      val sdramAddress = Output(UInt(13.W))
      val sdramDataIn = Input(UInt(16.W))
      val sdramDataOut = Output(UInt(16.W))
      val sdramDataDir = Output(Bool())
    })
  }
}

class HandheldMegaDrive extends Module with Core {
  import HandheldMegaDrive._

  val clockSystemHz = (mmcmVcoHz / systemDivider).toInt
  val framePeriodSec = clocksPerFrame.toDouble / clockSystemHz.toDouble
  val (displayMinHz, displayMaxHz) = ClocksV0.getClockDisplayHz(framePeriodSec)
  // Pick a divider comfortably inside [displayMinHz, displayMaxHz] (26 -> 28.91 MHz on Rev 4)
  val targetDisplayHz = ((displayMinHz.toDouble + displayMaxHz.toDouble) * 0.48)
  val displayDivider = (mmcmVcoHz / targetDisplayHz).round.toInt
    .max((mmcmVcoHz / displayMaxHz).ceil.toInt)
    .min((mmcmVcoHz / displayMinHz).floor.toInt)
  val clockDisplayHz = (mmcmVcoHz / displayDivider).toInt
  val clockSpiHz = (mmcmVcoHz / spiDivider).toInt

  val io = IO(new Bundle {
    val clocks = new ClocksV0(
      clockSystemHz = clockSystemHz,
      clockDisplayHz = clockDisplayHz,
      clockSpiHz = clockSpiHz,
    )
    val video = new VideoV0(
      videoWidth = 320,
      videoHeight = 224,
      colorDepthR = 4,
      colorDepthG = 4,
      colorDepthB = 4,
      framePeriod = framePeriodSec,
    )
    val audio = new AudioV0()
    val host = new HostV0()
    val input = new InputExtendedV0(numSlots = 2)
    val sdram = new SdramV0(chips = 1)
  })

  //////////////////////////////////
  // Clocks (MMCME2_ADV)
  //////////////////////////////////
  val mmcm = Module(new Mmcm(
    clockInHz = 50_000_000,
    divide = mmcmDivide,
    multiply = mmcmMultiply,
    outputs = Seq(
      (systemDivider, 0.0),          // 0: clk_sys       (53.683 MHz)
      (mdDivider, 0.0),              // 1: clk_md / ram  (107.366 MHz)
      (mdDivider, sdramOutPhase),    // 2: clk_sdram_out (107.366 MHz @ 270 deg)
      (spiDivider, 0.0),             // 3: clk_spi       (150.3125 MHz)
      (displayDivider, 0.0),         // 4: clk_display   (~28.9 MHz)
    ),
  ))
  mmcm.io.clockIn := io.clocks.clockIn50M
  io.clocks.clockOutSystem := mmcm.io.clockOuts(0)
  io.clocks.clockOutSpi := mmcm.io.clockOuts(3)
  io.clocks.clockOutDisplay := mmcm.io.clockOuts(4)
  io.clocks.locked := mmcm.io.locked

  //////////////////////////////////
  // MegaDrive Core Wrapper
  //////////////////////////////////
  val md = Module(new megadrive_gamebub)
  md.io.clock := clock
  md.io.reset := reset.asBool
  md.io.clockMd := mmcm.io.clockOuts(1)
  md.io.clockSdramOut := mmcm.io.clockOuts(2)

  //////////////////////////////////
  // Host State & Settings
  //////////////////////////////////
  val regCoreSetup = RegInit(false.B)
  val regCoreReset = RegInit(true.B)
  val regCoreFocus = RegInit(false.B)
  val regRomLoading = RegInit(false.B)
  val regSoftResetPulse = RegInit(false.B)
  // Default: Auto region (0), 6-button (bit2=1), Y/B/A layout (bit3=0), YM2612 (bit4=0), Audio filter On (bit5=1)
  val regSettings = RegInit("h00000024".U(32.W))

  regSoftResetPulse := false.B

  md.io.coreReset := regCoreReset || regRomLoading
  md.io.softReset := regSoftResetPulse
  md.io.corePause := !regCoreFocus && !regCoreReset && !regRomLoading
  md.io.cfgRegion := regSettings(1, 0)
  md.io.cfgSixBtn := regSettings(2)
  md.io.cfgFmMode := regSettings(4)
  md.io.cfgAudioFilter := regSettings(5)

  val hostMem = Wire(Flipped(new MemoryInterface(addressWidth = 32, dataWidth = 32)))
  hostMem.enable := io.host.mem.enable
  hostMem.write := io.host.mem.write
  hostMem.address := io.host.mem.address
  hostMem.dataWrite := io.host.mem.dataWrite
  hostMem.writeStrobe := "b1111".U
  io.host.mem.done := hostMem.done
  io.host.mem.dataRead := hostMem.dataRead

  val settingsInterface = RegisterMap(
    addressWidth = 16,
    dataWidth = 32,
    entries = Seq(
      0x2000 -> RegisterMap.Entry(
        32,
        read = RegisterMap.ReadFn((_: Bool) => 0.U),
        write = RegisterMap.WriteFn((write: Bool, data: UInt) =>
          when (write && data(0)) {
            regSoftResetPulse := true.B
          }
        ),
      ),
      0x2004 -> RegisterMap.Entry.rw(regSettings),
    ),
  )

  val romInterface = Wire(new MemoryInterface(addressWidth = 28, dataWidth = 32))
  md.io.romLoading := regRomLoading
  md.io.romEnable := romInterface.enable
  md.io.romWrite := romInterface.write
  md.io.romAddress := romInterface.address(23, 0)
  md.io.romDataWrite := romInterface.dataWrite
  romInterface.dataRead := md.io.romDataRead
  romInterface.done := md.io.romDone

  val saveInterface = Wire(new MemoryInterface(addressWidth = 28, dataWidth = 32))
  md.io.saveEnable := saveInterface.enable
  md.io.saveWrite := saveInterface.write
  md.io.saveAddress := saveInterface.address(15, 0)
  md.io.saveDataWrite := saveInterface.dataWrite
  saveInterface.dataRead := md.io.saveDataRead
  saveInterface.done := md.io.saveDone

  val raInterface = Wire(new MemoryInterface(addressWidth = 28, dataWidth = 32))
  md.io.raEnable := raInterface.enable
  md.io.raWrite := raInterface.write
  md.io.raAddress := raInterface.address(19, 0)
  raInterface.dataRead := md.io.raDataRead
  raInterface.done := md.io.raDone

  val regCommandHost = RegInit(VecInit(Seq.fill(8)(0.U(32.W))))
  val commandInterface = RegisterMap(
    addressWidth = 16,
    dataWidth = 32,
    entries = regCommandHost.zipWithIndex.map { case (r, i) =>
      (0x0000 + 4 * i) -> RegisterMap.Entry.rw(r)
    },
  )

  val defaultInterface = Wire(new MemoryInterface(addressWidth = 32, dataWidth = 32))
  defaultInterface.dataRead := 0.U
  defaultInterface.done := RegNext(defaultInterface.enable, false.B)

  hostMem <> MemoryMap(
    addressWidth = 32,
    dataWidth = 32,
    entries = Seq(
      0x00.U(8.W) -> settingsInterface,
      0x3.U(4.W)  -> romInterface,
      0x4.U(4.W)  -> saveInterface,
      0x6.U(4.W)  -> raInterface,
      0xF0.U(8.W) -> commandInterface,
    ),
    default = Some(defaultInterface),
  )

  //////////////////////////////////
  // Host -> Core Command Channel
  //////////////////////////////////
  val commandHostState = RegInit(CommandState.idle)
  io.host.commandHost.busy := commandHostState === CommandState.busy
  io.host.commandHost.done := commandHostState === CommandState.done
  io.host.commandHost.error := commandHostState === CommandState.error

  when (io.host.commandHost.request) {
    when (commandHostState === CommandState.idle) {
      val command = regCommandHost(0)(15, 0)
      val argument = regCommandHost(1)
      for (r <- regCommandHost) {
        r := 0.U
      }
      commandHostState := CommandState.done

      when (command === HostV0.CommandGetStatus.U) {
        when (!md.io.sdramReady) {
          regCommandHost(0) := HostV0.StatusInitialize.U
        } .elsewhen (regCoreSetup) {
          regCommandHost(0) := Mux(regCoreReset, HostV0.StatusCoreHalt.U, HostV0.StatusCoreRun.U)
        } .otherwise {
          regCommandHost(0) := HostV0.StatusSetup.U
        }
      } .elsewhen (command === HostV0.CommandSetupComplete.U) {
        regCoreSetup := true.B
      } .elsewhen (command === HostV0.CommandCoreRun.U) {
        regCoreReset := false.B
      } .elsewhen (command === HostV0.CommandCoreHalt.U) {
        regCoreReset := true.B
      } .elsewhen (command === HostV0.CommandNotifyFocus.U) {
        regCoreFocus := argument(0)
      } .elsewhen (command === HostV0.CommandFileWriteStart.U) {
        when (argument === FileRom.U) {
          regRomLoading := true.B
        }
      } .elsewhen (command === HostV0.CommandFileWriteEnd.U) {
        when (argument === FileRom.U) {
          regRomLoading := false.B
        }
      } .elsewhen (command === HostV0.CommandFileReadStart.U) {
        when (argument === FileSave.U) {
          regCommandHost(0) := SaveSizeBytes.U
        }
      } .elsewhen (command === HostV0.CommandFileReadEnd.U) {
        // Nothing to do
      } .otherwise {
        commandHostState := CommandState.error
      }
    }
  } .otherwise {
    commandHostState := CommandState.idle
  }

  // Core -> Host commands unused in initial build
  io.host.commandCore.request := false.B

  //////////////////////////////////
  // Controls (InputExtendedV0 -> P1/P2 6-Button MD Pads)
  //////////////////////////////////
  private def mapPad(slot: InputExtendedV0.Slot, altLayout: Bool): UInt = {
    val b = slot.buttons
    val active = slot.active
    // Default (altLayout=0): Y=A, B=B, A=C, L1=X, X=Y, R1=Z, Start=Start, Select=Mode
    // Alt     (altLayout=1): B=A, A=B, R1=C, Y=X, X=Y, L1=Z, Start=Start, Select=Mode
    val mdA = Mux(altLayout, b.b, b.y)
    val mdB = Mux(altLayout, b.a, b.b)
    val mdC = Mux(altLayout, b.r1, b.a)
    val mdX = Mux(altLayout, b.y, b.l1)
    val mdY = b.x
    val mdZ = Mux(altLayout, b.l1, b.r1)
    val mdStart = b.start
    val mdMode = b.select
    val raw = Cat(
      mdZ, mdY, mdX, mdMode, mdStart, mdC, mdB, mdA,
      b.up, b.down, b.left, b.right
    )
    Mux(active, raw, 0.U(12.W))
  }

  val altLayout = regSettings(3)
  md.io.p1Buttons := mapPad(io.input.slots(0), altLayout)
  md.io.p2Buttons := mapPad(io.input.slots(1), altLayout)

  //////////////////////////////////
  // Video & Audio
  //////////////////////////////////
  io.video.data.r := md.io.videoR
  io.video.data.g := md.io.videoG
  io.video.data.b := md.io.videoB
  io.video.dataEnable := md.io.videoDataEnable
  io.video.hblank := md.io.videoHblank
  io.video.vblank := md.io.videoVblank

  io.audio.left := md.io.audioLeft
  io.audio.right := md.io.audioRight

  //////////////////////////////////
  // SDRAM
  //////////////////////////////////
  io.sdram.clock := md.io.sdramClock.asClock
  io.sdram.cke := md.io.sdramCke.asUInt
  io.sdram.cs := md.io.sdramCs.asUInt
  io.sdram.ras := md.io.sdramRas
  io.sdram.cas := md.io.sdramCas
  io.sdram.we := md.io.sdramWe
  io.sdram.dqm := md.io.sdramDqm
  io.sdram.bank := md.io.sdramBank
  io.sdram.address := md.io.sdramAddress
  md.io.sdramDataIn := io.sdram.dataIn
  io.sdram.dataOut := md.io.sdramDataOut
  io.sdram.dataDir := md.io.sdramDataDir
}
