module SandboxTest where

import Codec.Picture (DynamicImage(..), Image(..), PixelRGB8(..), PixelRGBA8(..), generateImage, pixelAt)
import Codec.Picture.Sandbox
import Codec.Picture.Spng qualified as Spng
import Control.Concurrent (forkIO)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Control.Exception (bracket)
import Control.Monad (forM, forM_, replicateM, void)
import Crypto.Hash.MD5 qualified as MD5
import Data.Bits (shiftL, shiftR, (.&.), (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Builder qualified as BB
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Internal qualified as BI
import Data.ByteString.Lazy qualified as BL
import Data.Either (isLeft, isRight)
import Data.List (isSuffixOf, nub, sort, transpose)
import Data.Vector.Storable qualified as V
import Data.Word (Word64, Word8)
import Foreign (castPtr, nullPtr, peek, with)
import GHC.Clock (getMonotonicTimeNSec)
import System.Directory (listDirectory)
import System.Environment (getEnv)
import System.FilePath ((</>))
import Test.Tasty.HUnit (assertBool, assertEqual, assertFailure, (@?=))
import TurboJPEG2 qualified as TJ2

type Samples = (String, Int, Int, V.Vector Word8)

unit_jpegMetadata :: IO ()
unit_jpegMetadata = do
  jpeg <- B.readFile $ jpegDir </> "testorig.jpg"
  profile <- B.readFile $ jpegDir </> "test3.icc"
  let (part1, part2) = B.splitAt (B.length profile `div` 2) profile
      tiff = "MM\0*\0\0\0\8" <> B.replicate 6 0
      icc n part = (0xE2, "ICC_PROFILE\0" <> B.pack [n, 2] <> part)
      app0End = 4 + fromIntegral (B.index jpeg 4) * 256 + fromIntegral (B.index jpeg 5)
      segment (marker, body) = let len = B.length body + 2 in B.pack [0xFF, marker, fromIntegral (len `shiftR` 8), fromIntegral len] <> body
      metadata segments = fmap snd <$> sandboxedWith defaultLimits Right (B.take app0End jpeg <> foldMap segment segments <> B.drop app0End jpeg)
  metadata [(0xE1, "Exif\0\0" <> tiff), icc 2 part2, icc 1 part1] >>= (@?= Right (Metadata (Just profile) (Just tiff)))
  metadata [icc 1 part1] >>= (@?= Right (Metadata Nothing Nothing))
  metadata [] >>= (@?= Right (Metadata Nothing Nothing))

unit_webpConformance :: IO ()
unit_webpConformance = do
  sums <- map md5Entry . lines . filter (/= '\r') . BC.unpack <$> webpTestFile "libwebp_tests.md5"
  let files = nub [file | (name, _) <- sums, let (file, ext) = splitAt (length name - 4) name, ext `elem` [".pam", ".ppm"]]
  length files @?= 96
  forM_ files \file ->
    webpTestFile file >>= sandboxedWith defaultLimits Right >>= \case
      Right (image, _) | Just (ext, netpbm) <- netpbmFile image -> assertEqual file (lookup (file <> ext) sums) (Just $ md5Hex netpbm)
      Right _ -> assertFailure $ file <> ": decoded neither as RGB8 nor as RGBA8"
      Left e -> assertFailure $ file <> ": " <> e
  where
    md5Entry line = let (md5, name) = break (== ' ') line in (drop 2 name, md5)

unit_webpSources :: IO ()
unit_webpSources =
  forM_ [("tall-lossless.webp", "tall-lossless.pam", fmap snd . netpbmFile), ("tall-lossy-alpha.webp", "tall-lossy-alpha.pgm", alphaFile)] \(file, source, decodedFile) -> do
    expected <- webpTestFile source
    webpTestFile file >>= sandboxedWith defaultLimits Right >>= \case
      Right (image, _) -> assertBool (file <> ": decoded pixels differ from " <> source) $ decodedFile image == Just expected
      Left e -> assertFailure $ file <> ": " <> e

unit_webpScaledSources :: IO ()
unit_webpScaledSources =
  forM_ [("tall-lossless.webp", premultiplied), ("tall-lossy-alpha.webp", \(PixelRGBA8 _ _ _ a) -> [fromIntegral a])] \(file, samplesOf) -> do
    webp <- webpTestFile file
    Right (ImageRGBA8 full, _) <- sandboxedWith defaultLimits Right webp
    Right (ImageRGBA8 half, _) <- sandboxedWith defaultLimits (\(w, h) -> Right (w `div` 2, h `div` 2)) webp
    (imageWidth half, imageHeight half) @?= (imageWidth full `div` 2, imageHeight full `div` 2)
    let average x y = map ((/ 4) . sum) $ transpose [samplesOf $ pixelAt full (2 * x + i) (2 * y + j) | i <- [0, 1], j <- [0, 1]]
        differences = [abs (e - d) | y <- [0 .. imageHeight half - 1], x <- [0 .. imageWidth half - 1], (e, d) <- zip (average x y) (samplesOf $ pixelAt half x y)]
    assertBool (file <> ": scaled samples differ from the averages of the full decode by more than 2") $ all (<= 2) differences
  where
    premultiplied (PixelRGBA8 r g b a) = [fromIntegral c * fromIntegral a / 255 | c <- [r, g, b]] <> [fromIntegral a :: Double]

unit_webpAnimation :: IO ()
unit_webpAnimation = do
  still <- webpTestFile "test.webp"
  small <- webpTestFile "small_31x13.webp"
  Right (ImageRGB8 frame, _) <- sandboxedWith defaultLimits Right still
  let webp = animation (160, 150) [((16, 8), (128, 128), still), ((0, 0), (31, 13), small)]
      expected = generateImage (canvasPixel frame) 160 150
      canvasPixel img x y
        | x >= 16 && x < 144 && y >= 8 && y < 136, PixelRGB8 r g b <- pixelAt img (x - 16) (y - 8) = PixelRGBA8 r g b 255
        | otherwise = PixelRGBA8 0 0 0 0
  sandboxedWith defaultLimits Right webp >>= (@?= Right ("RGBA8", 160, 150, imageData expected)) . fmap (samples . fst)

unit_webpScaledAnimation :: IO ()
unit_webpScaledAnimation = do
  small <- webpTestFile "small_31x13.webp"
  let webp = animation (37, 13) [((2, 0), (31, 13), small)]
  Right (ImageRGBA8 canvas, _) <- sandboxedWith defaultLimits (const $ Right (19, 7)) webp
  (imageWidth canvas, imageHeight canvas) @?= (19, 7)
  [a | y <- [0 .. 6], x <- [0 .. 18], let PixelRGBA8 _ _ _ a = pixelAt canvas x y] @?= [if x >= 1 && x <= 16 then 255 else 0 | _ <- [0 .. 6 :: Int], x <- [0 .. 18 :: Int]]

unit_webpMetadata :: IO ()
unit_webpMetadata = do
  still <- webpTestFile "test.webp"
  let profile = B.pack $ take 1001 $ cycle [0 .. 255]
      payload = B.pack $ take 101 $ cycle [255, 254 .. 0]
      webp flags = riff [vp8x flags (128, 128), chunk "ICCP" profile, B.drop 12 still, chunk "EXIF" payload]
  forM_ [(webp 0x28, Metadata (Just profile) (Just payload)), (webp 0, Metadata Nothing Nothing), (still, Metadata Nothing Nothing)] \(input, expected) ->
    sandboxedWith defaultLimits Right input >>= (@?= Right expected) . fmap snd

unit_webpLimits :: IO ()
unit_webpLimits = do
  small <- webpTestFile "small_1x1.webp"
  lossless <- webpTestFile "tall-lossless.webp"
  lossyAlpha <- webpTestFile "tall-lossy-alpha.webp"
  let canvas size = animation size [((0, 0), (1, 1), small)]
  forM_ [(2, 16, canvas (512, 512), "512x512 canvas of a lossy frame"), (16, 64, lossless, "1024x4096 lossless image"), (16, 64, lossyAlpha, "1024x4096 lossy image with alpha")] \(refusedMB, memoryMB, webp, image) -> do
    sandboxedWith defaultLimits {memoryLimitMB = memoryMB} Right webp >>= assertBool (image <> " refused within " <> show memoryMB <> " MiB") . isRight
    sandboxedWith defaultLimits {memoryLimitMB = refusedMB} Right webp >>= (@?= Left "image is too large") . void
  sandboxedWith defaultLimits Right (canvas (16385, 16)) >>= (@?= Left "image side exceeds 16384") . void
  sandboxedWith defaultLimits {memoryLimitMB = 0} Right small >>= (@?= Left "invalid argument") . void
  sandboxedWith defaultLimits (const $ Left "size refused") small >>= (@?= Left "size refused") . void
  forM_ [(0, 1), (1, 0), (2, 1), (1, 2)] \size ->
    sandboxedWith defaultLimits (const $ Right size) small >>= (@?= Left "invalid decode options") . void
  sandboxedWith defaultLimits (const $ Right (4, 16)) lossless >>= assertBool "1024x4096 image refused at 4x16" . isRight
  forM_ [(3, 16), (4, 15)] \size ->
    sandboxedWith defaultLimits (const $ Right size) lossless >>= (@?= Left "invalid decode options") . void

unit_webpMemory :: IO ()
unit_webpMemory = do
  small <- webpTestFile "small_1x1.webp"
  let chunks = riff $ [vp8x 0 (1, 1)] <> replicate 1000000 (chunk "ABCD" "") <> [B.drop 12 small]
      decode memoryMB webp = decoded <$> decodeImageCounted unlimitedBudget (options defaultLimits {memoryLimitMB = memoryMB, timeoutMs = 0} Right) webp
  forM_ [(huffmanGroups 65536, "65536 Huffman groups", 256, 1024), (chunks, "1000000 chunks", 16, 256)] \(webp, image, refusedMB, memoryMB) -> do
    decode refusedMB webp >>= (@?= Left "image is too large") . void
    decode memoryMB webp >>= assertBool (image <> " refused within " <> show memoryMB <> " MiB") . isRight

unit_webpMalformed :: IO ()
unit_webpMalformed = do
  still <- webpTestFile "test.webp"
  let riffSizeAbove = B.take 4 still <> le 4 (B.length still - 7) <> B.drop 8 still
      notWebp = "RIFF" <> le 4 24 <> "WAVEfmt " <> B.replicate 16 0
      refused message input = sandboxedWith defaultLimits Right input >>= (@?= Left message) . void
  forM_ (["", notWebp] <> [B.take n still | n <- [1 .. 11]]) $ refused "unsupported image format"
  forM_ (riffSizeAbove : [B.take n still | n <- [12 .. B.length still - 1]]) $ refused "invalid WebP container"

unit_limits :: IO ()
unit_limits = do
  png <- largePng
  sandboxedWith defaultLimits {memoryLimitMB = 16} Right png >>= (@?= Left "image is too large") . void
  sandboxedWith defaultLimits Right png >>= assertBool "decoded within 256 MiB" . not . isLeft
  let rgb = generateImage (\x y -> PixelRGB8 (fromIntegral x) (fromIntegral y) (fromIntegral $ x + y)) 2000 1000
  progressive <- turboJpeg TJ2.TJPF_RGB TJ2.TJSAMP_444 TJ2.TJFLAG_PROGRESSIVE (2000, 1000) (imageData rgb)
  sandboxedWith defaultLimits {memoryLimitMB = 16} Right progressive >>= (@?= Left "image is too large") . void
  sandboxedWith defaultLimits Right progressive >>= assertBool "progressive JPEG decoded within 256 MiB" . not . isLeft
  sandboxedWith defaultLimits {timeoutMs = 1} Right png >>= (@?= Left "deadline exceeded") . void
  counted <- decodeImageCounted defaultBudget {base = 1000, perByte = 0, perPixel = const 0} (options defaultLimits Right) png
  void (decoded counted) @?= Left "budget exceeded"
  sandboxedWith defaultLimits (\(w, h) -> Right (w + 1, h)) png >>= (@?= Left "invalid decode options") . void
  jpeg <- B.readFile $ jpegDir </> "testorig.jpg"
  sandboxedWith defaultLimits (\(w, h) -> Right (w - 1, h)) jpeg >>= (@?= Left "invalid decode options") . void
  decodeImage (options defaultLimits Right) {maxPixels = maxBound} (jpegOfSize (37838, 37838) jpeg) >>= (@?= Left "image is too large") . void
  sandboxedWith defaultLimits Right "GIF89a" >>= (@?= Left "unsupported image format") . void
  ok <- decodeImageCounted defaultBudget (options defaultLimits Right) jpeg
  assertBool "iterations counted" $ iterations ok > 0
  (\(header, _, _) -> header) <$> decoded ok @?= Right (ImageHeader JPEG 227 149)

unit_traps :: IO ()
unit_traps = do
  loadSandboxByte defaultLimits {memoryLimitMB = 16} 0 >>= (@?= Right 0)
  loadSandboxByte defaultLimits {memoryLimitMB = 16} maxBound >>= (@?= Left "sandbox trap 1")
  treeSandbox defaultLimits {memoryLimitMB = 16} maxBound 200 >>= (@?= Left "sandbox trap 10")

unit_moduleOutputChecks :: IO ()
unit_moduleOutputChecks = do
  header [0, 1, 100, 200] "" >>= (@?= Right (ImageHeader JPEG 100 200))
  header [at + 16, 1, 1, 1] "unsupported image format\0" >>= (@?= Left "unsupported image format")
  forM_ [[0, 0, 1, 1], [0, 4, 1, 1], [0, 3, 0, 1], [0, 3, 65536, 1], [0, 3, 1, 0], [0, 3, 1, 65536], [maxBound, 1, 1, 1], [at + 16, 1, 1, 1]] \fields ->
    header fields "\0" >>= (@?= Left "invalid sandbox output")
  readSandboxHeader limits maxBound (words32 [0, 1, 1, 1]) >>= (@?= Left "invalid sandbox output")
  forM_ [(1, 1), (1, 2), (1, 4), (2, 2), (2, 3), (3, 2), (3, 3)] \(format, layout) ->
    output 0 format (2, 3) [0, 2, 3, layout, pixels, 0, 0, 0, 0] "" >>= (@?= Right ())
  output 16 3 (2, 3) [0, 2, 3, 2, pixels, pixels, 16, pixels, 16] "" >>= (@?= Right ())
  output 0 1 (2, 3) [at + 36, 2, 3, 2, pixels, 0, 0, 0, 0] "invalid decode options\0" >>= (@?= Left "invalid decode options")
  forM_
    [ (0, 1, (2, 3), [0, 2, 3, 3, pixels, 0, 0, 0, 0])
    , (0, 2, (2, 3), [0, 2, 3, 1, pixels, 0, 0, 0, 0])
    , (0, 2, (2, 3), [0, 2, 3, 4, pixels, 0, 0, 0, 0])
    , (0, 3, (2, 3), [0, 2, 3, 1, pixels, 0, 0, 0, 0])
    , (0, 3, (2, 3), [0, 2, 3, 4, pixels, 0, 0, 0, 0])
    , (0, 1, (2, 3), [0, 2, 3, 0, pixels, 0, 0, 0, 0])
    , (0, 1, (2, 3), [0, 2, 3, 5, pixels, 0, 0, 0, 0])
    , (0, 2, (3, 3), [0, 2, 3, 2, pixels, 0, 0, 0, 0])
    , (0, 2, (2, 2), [0, 2, 3, 2, pixels, 0, 0, 0, 0])
    , (0, 2, (2, 3), [0, 2, 3, 2, maxBound - 8, 0, 0, 0, 0])
    , (0, 3, (65535, 65535), [0, 65535, 65535, 3, pixels, 0, 0, 0, 0])
    , (0, 2, (2, 3), [0, 2, 3, 2, pixels, pixels, 64 * 1048576 + 1, 0, 0])
    , (0, 2, (2, 3), [0, 2, 3, 2, pixels, maxBound, 16, 0, 0])
    , (15, 3, (2, 3), [0, 2, 3, 2, pixels, 0, 0, pixels, 16])
    , (16, 3, (2, 3), [0, 2, 3, 2, pixels, 0, 0, maxBound, 16])
    , (0, 1, (2, 3), [maxBound, 2, 3, 2, pixels, 0, 0, 0, 0])
    , (0, 1, (2, 3), [at + 36, 2, 3, 2, pixels, 0, 0, 0, 0])
    ]
    \(size, format, request, fields) -> output size format request fields "\0" >>= (@?= Left "invalid sandbox output")
  readSandboxOutput limits 0 2 (2, 3) maxBound (words32 [0, 2, 3, 2, pixels, 0, 0, 0, 0]) >>= (@?= Left "invalid sandbox output")
  where
    limits = defaultLimits {memoryLimitMB = 16}
    at = 65536
    pixels = at + 64
    header fields text = readSandboxHeader limits at (words32 fields <> text)
    output size format request fields text = readSandboxOutput limits size format request at (words32 fields <> text)
    words32 = foldMap (le 4 . fromIntegral)

unit_neverEnding :: IO ()
unit_neverEnding = do
  (budget, t1) <- timed $ spinSandbox defaultLimits {timeoutMs = 0} 100000000
  budget @?= Left "budget exceeded"
  assertBool ("budget stop after " <> show t1) $ t1 < 10
  (deadline, t2) <- timed $ spinSandbox defaultLimits {timeoutMs = 100} maxBound
  deadline @?= Left "deadline exceeded"
  assertBool ("deadline stop after " <> show t2) $ t2 >= 0.1 && t2 < 1
  (recursion, t3) <- timed $ treeSandbox defaultLimits {timeoutMs = 0} 1000000 30
  recursion @?= Left "budget exceeded"
  assertBool ("recursion stop after " <> show t3) $ t3 < 1
  (recursionDeadline, t4) <- timed $ treeSandbox defaultLimits {timeoutMs = 100} maxBound 30
  recursionDeadline @?= Left "deadline exceeded"
  assertBool ("recursion deadline stop after " <> show t4) $ t4 >= 0.1 && t4 < 1

unit_concurrent :: IO ()
unit_concurrent = do
  inputs <- mapM B.readFile . take 8 =<< testFiles pngDir ".png"
  expected <- forM inputs \input -> fmap (samples . fst) <$> sandboxedWith defaultLimits Right input
  results <- replicateM 8 do
    done <- newEmptyMVar
    _ <- forkIO $ putMVar done =<< forM [1 :: Int .. 40] \i ->
      if even i
        then (== Left "sandbox trap 1") <$> loadSandboxByte defaultLimits {memoryLimitMB = 16} maxBound
        else (== expected) <$> forM inputs \input -> fmap (samples . fst) <$> sandboxedWith defaultLimits Right input
    pure done
  forM_ results \done -> takeMVar done >>= assertBool "every trap and decode as expected" . and

jpegDir, pngDir :: FilePath
jpegDir = "../jpeg-turbo/cbits/mozjpeg/testimages"
pngDir = "../JuicyPixels-spng/cbits/libspng/tests/images"

maxImagePixels :: Int
maxImagePixels = 2 ^ (28 :: Int)

testFiles :: FilePath -> String -> IO [FilePath]
testFiles dir ext = map (dir </>) . sort . filter (ext `isSuffixOf`) <$> listDirectory dir

webpTestFile :: FilePath -> IO ByteString
webpTestFile name = B.readFile . (</> name) =<< getEnv "WEBP_TEST_DATA"

options :: Limits -> ((Int, Int) -> Either String (Int, Int)) -> DecodeOptions
options l size = DecodeOptions {limits = l, maxPixels = maxImagePixels, outputSize = size . headerSize}

sandboxedWith :: Limits -> ((Int, Int) -> Either String (Int, Int)) -> ByteString -> IO (Either String (DynamicImage, Metadata))
sandboxedWith l size input = fmap withoutHeader <$> decodeImage (options l size) input

withoutHeader :: (ImageHeader, DynamicImage, Metadata) -> (DynamicImage, Metadata)
withoutHeader (_, img, metadata) = (img, metadata)

headerSize :: ImageHeader -> (Int, Int)
headerSize ImageHeader {width, height} = (width, height)

samples :: DynamicImage -> Samples
samples = \case
  ImageY8 (Image w h v) -> ("Y8", w, h, v)
  ImageRGB8 (Image w h v) -> ("RGB8", w, h, v)
  ImageRGBA8 (Image w h v) -> ("RGBA8", w, h, v)
  ImageCMYK8 (Image w h v) -> ("CMYK8", w, h, v)
  _ -> ("other", 0, 0, V.empty)

jpegOfSize :: (Int, Int) -> ByteString -> ByteString
jpegOfSize (w, h) jpeg = go 2
  where
    go i
      | B.index jpeg (i + 1) `elem` [0xC0, 0xC1, 0xC2] = B.take (i + 5) jpeg <> be16 h <> be16 w <> B.drop (i + 9) jpeg
      | otherwise = go (i + 2 + 256 * fromIntegral (B.index jpeg (i + 2)) + fromIntegral (B.index jpeg (i + 3)))
    be16 v = B.pack [fromIntegral (v `shiftR` 8), fromIntegral v]

largePng :: IO ByteString
largePng = either fail pure =<< Spng.encodePng (Spng.EncodeOptions 1 False Nothing) image
  where
    image = generateImage (\x y -> PixelRGBA8 (fromIntegral x) (fromIntegral y) 0 255) 4096 4096

turboJpeg :: TJ2.TJPF -> TJ2.TJSAMP -> TJ2.TJFLAG -> (Int, Int) -> V.Vector Word8 -> IO ByteString
turboJpeg pixelFormat subsamp flags (w, h) pixels =
  bracket TJ2.tjInitCompress TJ2.tjDestroy \tj -> with nullPtr \jpegPtr -> with 0 \sizePtr -> V.unsafeWith pixels \source -> do
    rc <- TJ2.tjCompress2 tj (castPtr source) (fromIntegral w) 0 (fromIntegral h) pixelFormat jpegPtr sizePtr subsamp 90 flags
    jpeg <- peek jpegPtr
    size <- peek sizePtr
    bytes <- if rc == 0 then B.packCStringLen (castPtr jpeg, fromIntegral size) else pure B.empty
    TJ2.tjFree jpeg
    if rc == 0 then pure bytes else assertFailure "JPEG encoding failed"

netpbmFile :: DynamicImage -> Maybe (String, ByteString)
netpbmFile = \case
  ImageRGB8 Image {imageWidth, imageHeight, imageData} ->
    Just (".ppm", BC.pack ("P6\n" <> show imageWidth <> " " <> show imageHeight <> "\n255\n") <> bytes imageData)
  ImageRGBA8 Image {imageWidth, imageHeight, imageData} ->
    Just (".pam", BC.pack ("P7\nWIDTH " <> show imageWidth <> "\nHEIGHT " <> show imageHeight <> "\nDEPTH 4\nMAXVAL 255\nTUPLTYPE RGB_ALPHA\nENDHDR\n") <> bytes imageData)
  _ -> Nothing

alphaFile :: DynamicImage -> Maybe ByteString
alphaFile = \case
  ImageRGBA8 Image {imageWidth, imageHeight, imageData} ->
    Just $ BC.pack ("P5\n" <> show imageWidth <> " " <> show imageHeight <> "\n255\n") <> bytes (V.generate (imageWidth * imageHeight) \i -> imageData V.! (4 * i + 3))
  _ -> Nothing

bytes :: V.Vector Word8 -> ByteString
bytes v = let (pixels, size) = V.unsafeToForeignPtr0 v in BI.fromForeignPtr pixels 0 size

md5Hex :: ByteString -> String
md5Hex = BC.unpack . BL.toStrict . BB.toLazyByteString . BB.byteStringHex . MD5.hash

animation :: (Int, Int) -> [((Int, Int), (Int, Int), ByteString)] -> ByteString
animation size frames = riff $ [vp8x 0x12 size, chunk "ANIM" (le 4 0 <> le 2 0)] <> map anmf frames
  where
    anmf ((x, y), (w, h), still) = chunk "ANMF" $ le 3 (x `div` 2) <> le 3 (y `div` 2) <> le 3 (w - 1) <> le 3 (h - 1) <> le 3 100 <> "\0" <> B.drop 12 still

huffmanGroups :: Int -> ByteString
huffmanGroups groups = riff [chunk "VP8L" $ bits stream <> B.replicate 8 0]
  where
    side = 1024
    stream =
      [(0x2f, 8), (side - 1, 14), (side - 1, 14), (1, 1), (0, 3)]
        <> transform 0
        <> transform 1
        <> [(0, 1), (0, 1), (1, 1), (0, 3), (0, 1)]
        <> byteCode
        <> byteCode
        <> concatMap simpleCode [0, 0, 0]
        <> concat [[(reversed (g .&. 0xff), 8), (reversed (g `shiftR` 8), 8)] | i <- [0 .. (side `div` 4) ^ (2 :: Int) - 1], let g = i `mod` groups]
        <> concatMap (trivialGroup . (.&. 0xff)) [0 .. groups - 1]
    transform t = [(1, 1), (t, 2), (0, 3), (0, 1)] <> trivialGroup 0
    trivialGroup green = concatMap simpleCode [green, 64, 32, 255, 0]
    simpleCode symbol = [(1, 1), (0, 1), (1, 1), (symbol, 8)]
    byteCode =
      [(0, 1), (8, 4)]
        <> [(fromEnum (s == 8 || s == 16), 3) | s <- [17, 18, 0, 1, 2, 3, 4, 5, 16, 6, 7, 8 :: Int]]
        <> [(1, 1), (2, 3), (42, 6), (0, 1)]
        <> concat (replicate 42 [(1, 1), (3, 2)])
        <> [(1, 1), (0, 2)]
    reversed v = foldl (\r i -> r .|. (((v `shiftR` i) .&. 1) `shiftL` (7 - i))) 0 [0 .. 7]

bits :: [(Int, Int)] -> ByteString
bits = B.pack . go (0 :: Word64) (0 :: Int)
  where
    go acc n fields
      | n >= 8 = fromIntegral acc : go (acc `shiftR` 8) (n - 8) fields
      | otherwise = case fields of
          (v, k) : rest -> go (acc .|. (fromIntegral v `shiftL` n)) (n + k) rest
          [] -> [fromIntegral acc | n > 0]

riff :: [ByteString] -> ByteString
riff chunks = "RIFF" <> le 4 (4 + B.length body) <> "WEBP" <> body
  where
    body = B.concat chunks

vp8x :: Word8 -> (Int, Int) -> ByteString
vp8x flags (w, h) = chunk "VP8X" $ B.pack [flags, 0, 0, 0] <> le 3 (w - 1) <> le 3 (h - 1)

chunk :: ByteString -> ByteString -> ByteString
chunk fourcc payload = fourcc <> le 4 (B.length payload) <> payload <> B.replicate (B.length payload `mod` 2) 0

le :: Int -> Int -> ByteString
le n v = B.pack [fromIntegral (v `shiftR` (8 * i)) | i <- [0 .. n - 1]]

timed :: IO a -> IO (a, Double)
timed action = do
  start <- getMonotonicTimeNSec
  result <- action
  end <- getMonotonicTimeNSec
  pure (result, fromIntegral (end - start) / 1e9)
