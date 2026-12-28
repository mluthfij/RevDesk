using SharpGen.Runtime;
using TabMon.Host;
using Vortice;
using Vortice.Direct3D11;
using Vortice.DXGI;

namespace TabMon.Windows;

/// <summary>
/// BGRA desktop to NV12 on the GPU with the D3D11 video processor: scaled into the letterbox rect,
/// turned back to desktop orientation, black around it, BT.601 limited range (what the decoder and
/// the SPS assume).
/// </summary>
internal sealed class VideoProcessorConverter : IDisposable
{
    private readonly ID3D11VideoDevice _videoDevice;
    private readonly ID3D11VideoContext _videoContext;
    private readonly ID3D11VideoProcessorEnumerator _enumerator;
    private readonly ID3D11VideoProcessor _processor;
    private readonly Dictionary<nint, ID3D11VideoProcessorInputView> _inputViews = [];
    private readonly Dictionary<nint, ID3D11VideoProcessorOutputView> _outputViews = [];

    private VideoProcessorConverter(ID3D11VideoDevice videoDevice, ID3D11VideoContext videoContext, ID3D11VideoProcessorEnumerator enumerator, ID3D11VideoProcessor processor)
    {
        _videoDevice = videoDevice;
        _videoContext = videoContext;
        _enumerator = enumerator;
        _processor = processor;
    }

    /// <summary>
    /// A converter for images of <paramref name="imageWidth"/>×<paramref name="imageHeight"/> (panel
    /// orientation, <paramref name="inputFormat"/>), or null with the reason when this GPU cannot.
    /// </summary>
    public static VideoProcessorConverter? TryCreate(
        D3DContext d3d, int imageWidth, int imageHeight, Format inputFormat, SourceRotation rotation,
        int width, int height, PixelRect content, int fps, out string? reason)
    {
        reason = null;
        var videoDevice = d3d.Device.QueryInterfaceOrNull<ID3D11VideoDevice>();
        var videoContext = d3d.Context.QueryInterfaceOrNull<ID3D11VideoContext>();
        ID3D11VideoProcessorEnumerator? enumerator = null;
        ID3D11VideoProcessor? processor = null;
        try
        {
            if (videoDevice is null || videoContext is null)
            {
                reason = "perangkat tanpa D3D11 video";
                return null;
            }
            var rate = new Rational((uint)Math.Max(1, fps), 1);
            var description = new VideoProcessorContentDescription
            {
                InputFrameFormat = VideoFrameFormat.Progressive,
                InputFrameRate = rate,
                InputWidth = (uint)imageWidth,
                InputHeight = (uint)imageHeight,
                OutputFrameRate = rate,
                OutputWidth = (uint)width,
                OutputHeight = (uint)height,
                Usage = VideoUsage.OptimalSpeed,
            };
            if (videoDevice.CreateVideoProcessorEnumerator(description, out enumerator).Failure || enumerator is null)
            {
                reason = "video processor tidak tersedia";
                return null;
            }
            if (!enumerator.CheckVideoProcessorFormat(inputFormat).HasFlag(VideoProcessorFormatSupport.Input))
            {
                reason = $"video processor tidak menerima {inputFormat}";
                return null;
            }
            if (!enumerator.CheckVideoProcessorFormat(Format.NV12).HasFlag(VideoProcessorFormatSupport.Output))
            {
                reason = "video processor tidak bisa menulis NV12";
                return null;
            }
            if (rotation != SourceRotation.Identity && !enumerator.VideoProcessorCaps.FeatureCaps.HasFlag(VideoProcessorFeatureCaps.Rotation))
            {
                reason = "video processor tidak bisa memutar gambar";
                return null;
            }
            if (videoDevice.CreateVideoProcessor(enumerator, 0, out processor).Failure || processor is null)
            {
                reason = "video processor gagal dibuat";
                return null;
            }
            Configure(videoContext, processor, imageWidth, imageHeight, rotation, width, height, content);
            var converter = new VideoProcessorConverter(videoDevice, videoContext, enumerator, processor);
            videoDevice = null;
            videoContext = null;
            enumerator = null;
            processor = null;
            return converter;
        }
        catch (SharpGenException e)
        {
            reason = e.Message;
            return null;
        }
        finally
        {
            processor?.Dispose();
            enumerator?.Dispose();
            videoContext?.Dispose();
            videoDevice?.Dispose();
        }
    }

    /// <summary>Converts <paramref name="input"/> (a long-lived texture: its view is cached) into <paramref name="output"/>.</summary>
    public void Convert(ID3D11Texture2D input, ID3D11Texture2D output)
    {
        var stream = new VideoProcessorStream
        {
            Enable = true,
            OutputIndex = 0,
            InputFrameOrField = 0,
            PastFrames = 0,
            FutureFrames = 0,
            InputSurface = InputView(input),
        };
        _videoContext.VideoProcessorBlt(_processor, OutputView(output), 0, [stream]).CheckError();
    }

    public void Dispose()
    {
        foreach (var view in _inputViews.Values) view.Dispose();
        foreach (var view in _outputViews.Values) view.Dispose();
        _inputViews.Clear();
        _outputViews.Clear();
        _processor.Dispose();
        _enumerator.Dispose();
        _videoContext.Dispose();
        _videoDevice.Dispose();
    }

    private static void Configure(ID3D11VideoContext context, ID3D11VideoProcessor processor, int imageWidth, int imageHeight, SourceRotation rotation, int width, int height, PixelRect content)
    {
        context.VideoProcessorSetStreamFrameFormat(processor, 0, VideoFrameFormat.Progressive);
        context.VideoProcessorSetStreamOutputRate(processor, 0, VideoProcessorOutputRate.Normal, false, null);
        // No driver "enhancements" (sharpening, noise reduction): text must stay as it is.
        context.VideoProcessorSetStreamAutoProcessingMode(processor, 0, false);
        context.VideoProcessorSetStreamSourceRect(processor, 0, true, new RawRect(0, 0, imageWidth, imageHeight));
        context.VideoProcessorSetStreamDestRect(processor, 0, true, new RawRect(content.X, content.Y, content.Right, content.Bottom));
        context.VideoProcessorSetOutputTargetRect(processor, true, new RawRect(0, 0, width, height));
        context.VideoProcessorSetOutputBackgroundColor(processor, false, new VideoColor { Rgba = new VideoColorRgba { R = 0, G = 0, B = 0, A = 1 } });
        context.VideoProcessorSetStreamRotation(processor, 0, rotation != SourceRotation.Identity, rotation switch
        {
            SourceRotation.Rotate90 => VideoProcessorRotation.Rotation90,
            SourceRotation.Rotate180 => VideoProcessorRotation.Rotation180,
            SourceRotation.Rotate270 => VideoProcessorRotation.Rotation270,
            _ => VideoProcessorRotation.Identity,
        });
        using var context1 = context.QueryInterfaceOrNull<ID3D11VideoContext1>();
        if (context1 is not null)
        {
            // The explicit DXGI colour spaces; drivers honour these more reliably than the legacy flags.
            context1.VideoProcessorSetStreamColorSpace1(processor, 0, ColorSpaceType.RgbFullG22NoneP709);
            context1.VideoProcessorSetOutputColorSpace1(processor, ColorSpaceType.YcbcrStudioG22LeftP601);
        }
        else
        {
            context.VideoProcessorSetStreamColorSpace(processor, 0, new VideoProcessorColorSpace { Usage = 0, RGB_Range = 0, YCbCr_Matrix = 0, Nominal_Range = (uint)VideoProcessorNominalRange.Range_0_255 });
            context.VideoProcessorSetOutputColorSpace(processor, new VideoProcessorColorSpace { Usage = 0, RGB_Range = 1, YCbCr_Matrix = 0, Nominal_Range = (uint)VideoProcessorNominalRange.Range_16_235 });
        }
    }

    private ID3D11VideoProcessorInputView InputView(ID3D11Texture2D texture)
    {
        if (_inputViews.TryGetValue(texture.NativePointer, out var view)) return view;
        var description = new VideoProcessorInputViewDescription
        {
            FourCC = 0,
            ViewDimension = VideoProcessorInputViewDimension.Texture2D,
            Texture2D = new Texture2DVideoProcessorInputView { MipSlice = 0, ArraySlice = 0 },
        };
        view = _videoDevice.CreateVideoProcessorInputView(texture, _enumerator, description);
        _inputViews[texture.NativePointer] = view;
        return view;
    }

    private ID3D11VideoProcessorOutputView OutputView(ID3D11Texture2D texture)
    {
        if (_outputViews.TryGetValue(texture.NativePointer, out var view)) return view;
        var description = new VideoProcessorOutputViewDescription
        {
            ViewDimension = VideoProcessorOutputViewDimension.Texture2D,
            Texture2D = new Texture2DVideoProcessorOutputView { MipSlice = 0 },
        };
        view = _videoDevice.CreateVideoProcessorOutputView(texture, _enumerator, description);
        _outputViews[texture.NativePointer] = view;
        return view;
    }
}
